defmodule ExAws.Config.AuthCache do
  @moduledoc false

  use GenServer

  # http://docs.aws.amazon.com/AWSEC2/latest/UserGuide/iam-roles-for-amazon-ec2.html

  @refresh_lead_time Application.compile_env(:ex_aws, :auth_refresh_lead_time, 300_000)
  @instance_auth_key :aws_instance_auth
  @pod_identity_auth_key :aws_pod_identity_auth

  # Callers stop using credentials this long before they expire.
  @validity_margin 60_000
  # After a failed fetch, callers get the same error without a new fetch for this long.
  @fail_fast_window 5_000
  @retry_base 30_000
  @retry_cap 120_000
  @min_refresh_interval 30_000

  defmodule AuthConfigAdapter do
    @moduledoc false

    @doc "Compute the awscli auth information."
    @callback adapt_auth_config(auth :: map, profile :: String.t(), expiration :: integer) :: any
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put(opts, :name, __MODULE__))
  end

  def get(config), do: cached_or_fetch(@instance_auth_key, config)

  def get(:pod_identity, config), do: cached_or_fetch(@pod_identity_auth_key, config)

  def get(profile, expiration) do
    case :ets.lookup(__MODULE__, {:awscli, profile}) do
      [{{:awscli, ^profile}, auth_config}] ->
        auth_config

      [] ->
        GenServer.call(__MODULE__, {:refresh_awscli_config, profile, expiration}, 30_000)
    end
  end

  ## Callbacks

  def init(:ok) do
    ets = :ets.new(__MODULE__, [:named_table, read_concurrency: true])
    {:ok, ets}
  end

  # A failed fetch is raised again in the caller: raised here, it would crash
  # the cache, and repeated failures would make ExAws.Supervisor stop :ex_aws.
  def handle_call({:fetch, key, config}, _from, ets) do
    reply =
      with :none <- valid_cached(ets, key),
           :none <- recent_failure(ets, key) do
        case fetch_and_store(key, config, ets) do
          {:error, _kind, _reason, _stacktrace} = error ->
            :ets.insert(ets, {{:last_failure, key}, now(), error})
            error

          result ->
            result
        end
      end

    {:reply, reply, ets}
  end

  def handle_call({:refresh_awscli_config, profile, expiration}, _from, ets) do
    case :ets.lookup(ets, {:awscli, profile}) do
      [{{:awscli, ^profile}, auth}] ->
        {:reply, auth, ets}

      [] ->
        auth = refresh_awscli_config(profile, expiration, ets)
        {:reply, auth, ets}
    end
  end

  # Callers keep the cached credentials while a background refresh fails; it
  # retries until they expire, then the next caller fetches.
  def handle_info({:refresh, key, config, attempt, timer}, ets) do
    if :ets.lookup(ets, {:timer, key}) == [{{:timer, key}, timer}] do
      background_refresh(key, config, attempt, ets)
    end

    {:noreply, ets}
  end

  def handle_info({:refresh_awscli_config, profile, expiration}, ets) do
    refresh_awscli_config(profile, expiration, ets)
    {:noreply, ets}
  end

  def refresh_awscli_config(profile, expiration, ets) do
    auth =
      try do
        ExAws.Config.awscli_auth_credentials(profile)
      rescue
        e ->
          require Logger

          Logger.error(
            "Failed to refresh AWS CLI config for profile #{profile}: #{Exception.format(:error, e, __STACKTRACE__)}"
          )

          nil
      end

    auth =
      if auth do
        case ExAws.Config.awscli_auth_adapter() do
          nil ->
            auth

          adapter ->
            attempt_credentials_refresh(adapter, auth, profile, expiration)
        end
      else
        nil
      end

    refresh_interval =
      if auth && Map.get(auth, :expiration) do
        interval = next_refresh_in(auth)

        if interval > 0 do
          max(interval, expiration)
        else
          expiration
        end
      else
        expiration
      end

    Process.send_after(self(), {:refresh_awscli_config, profile, expiration}, refresh_interval)

    if auth do
      :ets.insert(ets, {{:awscli, profile}, auth})
    end

    auth
  end

  defp attempt_credentials_refresh(adapter, auth, profile, expiration, retries \\ 6) do
    case adapter.adapt_auth_config(auth, profile, expiration) do
      {:error, error} when retries == 1 ->
        Process.send_after(self(), {:refresh_awscli_config, profile, expiration}, expiration)

        raise "Couldn't get credentials from auth adapter after 6 retries, last error was #{inspect(error)}"

      {:error, _error} ->
        Process.sleep(:rand.uniform(5_000))
        attempt_credentials_refresh(adapter, auth, profile, expiration, retries - 1)

      # Always store a map on AuthCache
      auth when is_map(auth) ->
        auth
    end
  end

  defp cached_or_fetch(key, config) do
    case valid_cached(__MODULE__, key) do
      {:ok, auth} ->
        auth

      :none ->
        case GenServer.call(__MODULE__, {:fetch, key, config}, 30_000) do
          {:ok, auth} -> auth
          {:error, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
        end
    end
  end

  defp valid_cached(ets, key) do
    case :ets.lookup(ets, key) do
      [{^key, auth}] -> if expires_in(auth) > @validity_margin, do: {:ok, auth}, else: :none
      [] -> :none
    end
  end

  defp recent_failure(ets, key) do
    case :ets.lookup(ets, {:last_failure, key}) do
      [{_, failed_at, error}] -> if now() - failed_at < @fail_fast_window, do: error, else: :none
      [] -> :none
    end
  end

  defp fetch_and_store(key, config, ets) do
    case capture(fn -> fetch_valid(key, config) end) do
      {:ok, :unavailable} ->
        {:ok, %{}}

      {:ok, auth} = result ->
        store(key, config, auth, ets)
        result

      error ->
        error
    end
  end

  defp background_refresh(key, config, attempt, ets) do
    case fetch_and_store(key, config, ets) do
      {:error, kind, reason, stacktrace} ->
        require Logger

        Logger.error(
          "Failed to refresh AWS credentials: #{Exception.format(kind, reason, stacktrace)}"
        )

        if valid_cached(ets, key) != :none do
          schedule_refresh(key, config, retry_delay(attempt), attempt + 1, ets)
        end

      _result ->
        :ok
    end
  end

  defp store(key, config, auth, ets) do
    :ets.insert(ets, {key, auth})
    :ets.delete(ets, {:last_failure, key})
    schedule_refresh(key, config, refresh_delay(auth), 0, ets)
  end

  # Only the timer stored for a key runs, so a fetch by a caller after expiry
  # does not leave a second refresh chain behind the background one.
  defp schedule_refresh(key, config, delay, attempt, ets) do
    timer = make_ref()
    :ets.insert(ets, {{:timer, key}, timer})
    Process.send_after(self(), {:refresh, key, config, attempt, timer}, delay)
  end

  @doc false
  def refresh_delay(auth), do: max(next_refresh_in(auth), @min_refresh_interval)

  @doc false
  def retry_delay(attempt), do: min(@retry_base * Integer.pow(2, attempt), @retry_cap)

  defp now(), do: System.monotonic_time(:millisecond)

  # Credentials a caller could not use are a failed fetch, so they are not stored and
  # do not arm a refresh timer.
  defp fetch_valid(key, config) do
    case fetch(key, config) do
      :unavailable ->
        :unavailable

      auth ->
        if expires_in(auth) <= @validity_margin do
          raise "AWS credentials from the #{source_name(key)} expire within #{div(@validity_margin, 1000)} s or have no readable expiration"
        end

        auth
    end
  end

  defp source_name(@instance_auth_key), do: "instance role"
  defp source_name(@pod_identity_auth_key), do: "pod identity"

  defp fetch(@instance_auth_key, config), do: ExAws.InstanceMeta.security_credentials(config)

  defp fetch(@pod_identity_auth_key, config) do
    if ExAws.PodIdentity.available?() do
      ExAws.PodIdentity.security_credentials(config)
    else
      :unavailable
    end
  end

  defp capture(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:error, kind, reason, __STACKTRACE__}
  end

  defp next_refresh_in(auth), do: max(0, expires_in(auth) - @refresh_lead_time)

  # Milliseconds until the credentials expire; 0 when the expiration is absent or unreadable.
  defp expires_in(%{expiration: expiration}) when is_integer(expiration) do
    (expiration - System.os_time(:second)) * 1000
  end

  defp expires_in(%{expiration: expiration}) when is_binary(expiration) do
    case NaiveDateTime.from_iso8601(expiration) do
      {:ok, expires_at} -> NaiveDateTime.diff(expires_at, NaiveDateTime.utc_now(), :millisecond)
      {:error, _reason} -> 0
    end
  end

  defp expires_in(_auth), do: 0
end
