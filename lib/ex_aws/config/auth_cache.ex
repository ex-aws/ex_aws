defmodule ExAws.Config.AuthCache do
  @moduledoc false

  use GenServer

  # http://docs.aws.amazon.com/AWSEC2/latest/UserGuide/iam-roles-for-amazon-ec2.html

  @refresh_lead_time Application.compile_env(:ex_aws, :auth_refresh_lead_time, 300_000)
  @instance_auth_key :aws_instance_auth
  @pod_identity_auth_key :aws_pod_identity_auth

  defmodule AuthConfigAdapter do
    @moduledoc false

    @doc "Compute the awscli auth information."
    @callback adapt_auth_config(auth :: map, profile :: String.t(), expiration :: integer) :: any
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put(opts, :name, __MODULE__))
  end

  def get(config), do: refresh_if_required(@instance_auth_key, config)

  def get(:pod_identity, config), do: refresh_if_required(@pod_identity_auth_key, config)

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

  # A failed refresh is raised again in the caller: raised here, it would crash
  # the cache, and repeated failures would make ExAws.Supervisor stop :ex_aws.
  def handle_call({:refresh, key, config}, _from, ets) do
    {:reply, capture(fn -> refresh(key, config, ets) end), ets}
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

  # A failed background refresh keeps the cached credentials; the next call
  # after they expire refreshes them again.
  def handle_info({:refresh, key, config}, ets) do
    log_failure(capture(fn -> refresh(key, config, ets) end))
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

  defp refresh_if_required(key, config) do
    case :ets.lookup(__MODULE__, key) do
      [{^key, cached_auth}] ->
        if next_refresh_in(cached_auth) > 0 do
          cached_auth
        else
          call_refresh({:refresh, key, config})
        end

      [] ->
        call_refresh({:refresh, key, config})
    end
  end

  defp refresh(key, config, ets) do
    case :ets.lookup(ets, key) do
      [{^key, cached_auth}] ->
        if next_refresh_in(cached_auth) > @refresh_lead_time do
          cached_auth
        else
          refresh_now(key, config, ets)
        end

      [] ->
        refresh_now(key, config, ets)
    end
  end

  defp refresh_now(key, config, ets) do
    case fetch(key, config) do
      :unavailable ->
        %{}

      auth ->
        :ets.insert(ets, {key, auth})
        Process.send_after(__MODULE__, {:refresh, key, config}, next_refresh_in(auth))
        auth
    end
  end

  defp fetch(@instance_auth_key, config), do: ExAws.InstanceMeta.security_credentials(config)

  defp fetch(@pod_identity_auth_key, config) do
    if ExAws.PodIdentity.available?() do
      ExAws.PodIdentity.security_credentials(config)
    else
      :unavailable
    end
  end

  defp call_refresh(request) do
    case GenServer.call(__MODULE__, request, 30_000) do
      {:ok, auth} -> auth
      {:error, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp capture(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:error, kind, reason, __STACKTRACE__}
  end

  defp log_failure({:ok, _auth}), do: :ok

  defp log_failure({:error, kind, reason, stacktrace}) do
    require Logger

    Logger.error(
      "Failed to refresh AWS credentials: #{Exception.format(kind, reason, stacktrace)}"
    )
  end

  defp next_refresh_in(%{expiration: expiration}) when is_integer(expiration) do
    try do
      expires_in_ms = (expiration - System.os_time(:second)) * 1000

      # refresh lead_time before auth expires, unless the time has passed
      # otherwise refresh needed now
      max(0, expires_in_ms - @refresh_lead_time)
    rescue
      _e -> 0
    end
  end

  defp next_refresh_in(%{expiration: expiration}) when is_binary(expiration) do
    try do
      expires_in_ms =
        expiration
        |> NaiveDateTime.from_iso8601!()
        |> NaiveDateTime.diff(NaiveDateTime.utc_now(), :millisecond)

      # refresh lead_time before auth expires, unless the time has passed
      # otherwise refresh needed now
      max(0, expires_in_ms - @refresh_lead_time)
    rescue
      _e -> 0
    end
  end

  defp next_refresh_in(_), do: 0
end
