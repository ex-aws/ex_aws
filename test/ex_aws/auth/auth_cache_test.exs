defmodule ExAws.AuthCacheTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mox

  @response {:ok, %{status_code: 200, body: %{}}}

  @config [
    http_client: ExAws.Request.HttpMock,
    access_key_id: [{:awscli, "xpto", 1}],
    secret_access_key: [{:awscli, "xpto", 1}]
  ]

  defmodule SleepAdapter do
    @moduledoc false

    @behaviour ExAws.Config.AuthCache.AuthConfigAdapter

    @config %{
      access_key_id: "AKIAIOSFODNN7EXAMPLE",
      secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
      region: "us-east-1"
    }

    @impl true
    def adapt_auth_config(_config, _profile, _expiration) do
      Process.sleep(200)
      @config
    end
  end

  setup do
    Application.put_env(:ex_aws, :awscli_auth_adapter, SleepAdapter)

    :ok
  end

  test "using adapter does not leak dirty cache" do
    parent = self()

    op = %ExAws.Operation.S3{
      body: "",
      bucket: "",
      headers: %{},
      http_method: :get,
      params: [],
      parser: & &1,
      path: "/",
      resource: "",
      service: :s3,
      stream_builder: nil
    }

    spawn(fn ->
      ExAws.Request.HttpMock
      |> expect(:request, fn _method, _url, _body, _headers, _opts ->
        @response
      end)

      result = ExAws.request(op, @config)
      send(parent, result)
    end)

    ExAws.Request.HttpMock
    |> expect(:request, fn _method, _url, _body, _headers, _opts ->
      @response
    end)

    Process.sleep(100)
    assert ExAws.request(op, @config) == @response

    assert_receive @response, 1000
  end

  test "using adapter retries when there is an error" do
    # The flaky adapter simulates failures on the adapter side
    # for a few a tries and then returns a successful response.

    defmodule FlakyAdapter do
      @moduledoc false

      @behaviour ExAws.Config.AuthCache.AuthConfigAdapter

      @config %{
        access_key_id: "AKIAIOSFODNN7EXAMPLE",
        secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        region: "us-east-1"
      }

      def init do
        :ets.new(__MODULE__, [:named_table, :set, :public, read_concurrency: true])
        :ets.insert(__MODULE__, {:count, 0})
      end

      @impl true
      def adapt_auth_config(_config, _profile, _expiration) do
        [count: count] = :ets.lookup(__MODULE__, :count)

        if count < 3 do
          :ets.insert(__MODULE__, {:count, count + 1})
          {:error, %{status_code: 400, body: "Throttling", reason: "Throttling"}}
        else
          @config
        end
      end
    end

    FlakyAdapter.init()
    Application.put_env(:ex_aws, :awscli_auth_adapter, FlakyAdapter)

    op = %ExAws.Operation.S3{
      body: "",
      bucket: "",
      headers: %{},
      http_method: :get,
      params: [],
      parser: & &1,
      path: "/",
      resource: "",
      service: :s3,
      stream_builder: nil
    }

    ExAws.Request.HttpMock
    |> expect(:request, fn _method, _url, _body, _headers, _opts ->
      @response
    end)

    Process.sleep(100)
    assert ExAws.request(op, @config) == @response
  end

  test "using adapter caches the credentials until TTL" do
    defmodule CacheAdapter do
      @moduledoc false

      @behaviour ExAws.Config.AuthCache.AuthConfigAdapter

      @config %{
        access_key_id: "AKIAIOSFODNN7EXAMPLE",
        secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        region: "us-east-1",
        expiration: System.os_time(:second) + 3600
      }

      def init do
        :ets.new(__MODULE__, [:named_table, :set, :public, read_concurrency: true])
        :ets.insert(__MODULE__, {:count, 0})
      end

      @impl true
      def adapt_auth_config(_config, _profile, _expiration) do
        [count: count] = :ets.lookup(__MODULE__, :count)
        :ets.insert(__MODULE__, {:count, count + 1})
        @config
      end

      def get_count do
        [count: count] = :ets.lookup(__MODULE__, :count)
        count
      end
    end

    CacheAdapter.init()
    Application.put_env(:ex_aws, :awscli_auth_adapter, CacheAdapter)

    config_unique = [
      http_client: ExAws.Request.HttpMock,
      access_key_id: [{:awscli, "unique_profile", 1}],
      secret_access_key: [{:awscli, "unique_profile", 1}]
    ]

    op = %ExAws.Operation.S3{
      body: "",
      bucket: "",
      headers: %{},
      http_method: :get,
      params: [],
      parser: & &1,
      path: "/",
      resource: "",
      service: :s3,
      stream_builder: nil
    }

    ExAws.Request.HttpMock
    |> expect(:request, fn _method, _url, _body, _headers, _opts ->
      @response
    end)
    |> expect(:request, fn _method, _url, _body, _headers, _opts ->
      @response
    end)

    Process.sleep(100)
    assert ExAws.request(op, config_unique) == @response

    assert ExAws.request(op, config_unique) == @response

    Process.sleep(100)

    assert CacheAdapter.get_count() == 1
  end

  describe "instance role" do
    setup :set_mox_global

    setup do
      on_exit(&restart_auth_cache/0)
    end

    test "a failed fetch raises in the caller, then fails fast without a new request" do
      requests = stub_http(fn _url -> {:ok, %{status_code: 500, body: ""}} end)
      cache = Process.whereis(ExAws.Config.AuthCache)

      assert_raise RuntimeError, ~r/Instance Meta Error: HTTP response status code 500/, fn ->
        instance_role_config()
      end

      after_first = :counters.get(requests, 1)

      # More failures than ExAws.Supervisor's restart intensity allows; the
      # last one has another config, as the window is per source.
      for region <- ["us-east-1", "us-east-1", "us-east-1", "us-east-1", "eu-west-1"] do
        assert_raise RuntimeError, ~r/Instance Meta Error: HTTP response status code 500/, fn ->
          instance_role_config(region: region)
        end
      end

      assert :counters.get(requests, 1) == after_first
      assert Process.whereis(ExAws.Config.AuthCache) == cache
    end

    test "after the fail-fast window a caller fetches again" do
      stub_http(fn _url -> {:ok, %{status_code: 500, body: ""}} end)
      assert_raise RuntimeError, fn -> instance_role_config() end

      age_failure(:aws_instance_auth, 2_000)
      stub_http(&instance_role_response/1)

      assert instance_role_config().access_key_id == "AKIDINSTANCE"
    end

    test "concurrent callers on an empty cache share one fetch" do
      requests = stub_http(&instance_role_response/1)

      keys =
        1..2
        |> Enum.map(fn _ -> Task.async(fn -> instance_role_config().access_key_id end) end)
        |> Task.await_many()

      assert keys == ["AKIDINSTANCE", "AKIDINSTANCE"]
      # The role name, then its credentials.
      assert :counters.get(requests, 1) == 2
    end

    test "credentials that expire inside the lead time do not start a refresh loop" do
      requests = stub_http(&instance_role_response(&1, expires_in: 180))

      instance_role_config()
      Process.sleep(300)

      assert :counters.get(requests, 1) == 2
    end

    test "a failed background refresh logs, keeps serving the cached credentials and retries" do
      stub_http(&instance_role_response/1)
      config = instance_role_config()
      cache = Process.whereis(ExAws.Config.AuthCache)
      cached = :ets.lookup(ExAws.Config.AuthCache, :aws_instance_auth)
      timer = timer(:aws_instance_auth)

      requests = stub_http(fn _url -> {:ok, %{status_code: 500, body: ""}} end)

      log = capture_log(fn -> run_refresh(cache, :aws_instance_auth, config, 0, timer) end)

      assert log =~ "Failed to refresh AWS credentials"
      assert log =~ "Instance Meta Error: HTTP response status code 500"
      assert Process.whereis(ExAws.Config.AuthCache) == cache
      assert :ets.lookup(ExAws.Config.AuthCache, :aws_instance_auth) == cached
      assert timer(:aws_instance_auth) != timer

      after_refresh = :counters.get(requests, 1)
      assert instance_role_config().access_key_id == "AKIDINSTANCE"
      assert :counters.get(requests, 1) == after_refresh
    end

    test "a background retry that succeeds stores the new credentials" do
      stub_http(&instance_role_response/1)
      config = instance_role_config()
      cache = Process.whereis(ExAws.Config.AuthCache)

      stub_http(fn _url -> {:ok, %{status_code: 500, body: ""}} end)

      capture_log(fn ->
        run_refresh(cache, :aws_instance_auth, config, 0, timer(:aws_instance_auth))
      end)

      stub_http(&instance_role_response(&1, key: "AKIDNEW"))
      retry_timer = timer(:aws_instance_auth)
      run_refresh(cache, :aws_instance_auth, config, 1, retry_timer)

      assert instance_role_config().access_key_id == "AKIDNEW"
      assert timer(:aws_instance_auth) != retry_timer
    end

    for {label, expiration} <- [
          {"expire within the margin", 30},
          {"have no readable expiration", "garbage"}
        ] do
      test "fetched credentials that #{label} are a failed fetch" do
        expiration = unquote(expiration)
        expiration = if is_integer(expiration), do: expires_at(expiration), else: expiration
        requests = stub_http(&instance_role_response(&1, expiration: expiration))

        assert_raise RuntimeError, ~r/expire within 60 s or have no readable expiration/, fn ->
          instance_role_config()
        end

        assert_raise RuntimeError, ~r/expire within 60 s/, fn -> instance_role_config() end
        assert :counters.get(requests, 1) == 2
        assert :ets.lookup(ExAws.Config.AuthCache, :aws_instance_auth) == []
        assert :ets.lookup(ExAws.Config.AuthCache, {:timer, :aws_instance_auth}) == []
      end
    end

    test "a background refresh stops once the credentials are no longer valid" do
      stub_http(&instance_role_response/1)
      config = instance_role_config()
      cache = Process.whereis(ExAws.Config.AuthCache)
      timer = timer(:aws_instance_auth)
      put_cached(:aws_instance_auth, expires_at(30))

      stub_http(fn _url -> {:ok, %{status_code: 500, body: ""}} end)
      capture_log(fn -> run_refresh(cache, :aws_instance_auth, config, 0, timer) end)

      assert timer(:aws_instance_auth) == timer

      assert_raise RuntimeError, ~r/Instance Meta Error: HTTP response status code 500/, fn ->
        instance_role_config()
      end
    end

    test "a superseded refresh timer does nothing" do
      stub_http(&instance_role_response/1)
      config = instance_role_config()
      cache = Process.whereis(ExAws.Config.AuthCache)

      requests = stub_http(&instance_role_response/1)
      run_refresh(cache, :aws_instance_auth, config, 0, make_ref())

      assert :counters.get(requests, 1) == 0
    end
  end

  describe "pod identity" do
    setup :set_mox_global

    @describetag :tmp_dir
    setup %{tmp_dir: tmp_dir} do
      token_file = Path.join(tmp_dir, "token")
      File.write!(token_file, "pod-token")
      System.put_env("AWS_CONTAINER_CREDENTIALS_FULL_URI", "http://169.254.170.23/v1/credentials")
      System.put_env("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE", token_file)

      on_exit(fn ->
        System.delete_env("AWS_CONTAINER_CREDENTIALS_FULL_URI")
        System.delete_env("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE")
        restart_auth_cache()
      end)
    end

    test "a failed fetch raises in the caller and leaves the cache running" do
      stub_http(fn _url -> {:ok, %{status_code: 500, body: "unavailable"}} end)
      cache = Process.whereis(ExAws.Config.AuthCache)

      for _attempt <- 1..5 do
        assert_raise RuntimeError, ~r/Pod Identity Error: "HTTP 500: unavailable"/, fn ->
          pod_identity_config()
        end
      end

      assert Process.whereis(ExAws.Config.AuthCache) == cache
    end

    test "a malformed credentials body does not reach the error message" do
      stub_http(fn _url ->
        {:ok,
         %{
           status_code: 200,
           body: ~s({"AccessKeyId": "AKIDLEAK", "SecretAccessKey": "SECRETLEAK")
         }}
      end)

      error = assert_raise RuntimeError, fn -> pod_identity_config() end

      assert error.message =~ "Failed to decode credentials JSON"
      refute error.message =~ "LEAK"
    end

    test "a pod identity failure leaves the cached instance-role credentials alone" do
      stub_http(&instance_role_response/1)
      instance_role_config()
      cached = :ets.lookup(ExAws.Config.AuthCache, :aws_instance_auth)

      stub_http(fn _url -> {:ok, %{status_code: 500, body: "unavailable"}} end)
      assert_raise RuntimeError, fn -> pod_identity_config() end

      assert :ets.lookup(ExAws.Config.AuthCache, :aws_instance_auth) == cached
    end

    test "without the environment it returns no credentials and stores nothing" do
      System.delete_env("AWS_CONTAINER_CREDENTIALS_FULL_URI")
      requests = stub_http(fn _url -> {:ok, %{status_code: 500, body: ""}} end)

      assert ExAws.Config.AuthCache.get(:pod_identity, %{}) == %{}
      assert :ets.lookup(ExAws.Config.AuthCache, :aws_pod_identity_auth) == []
      assert :ets.lookup(ExAws.Config.AuthCache, {:last_failure, :aws_pod_identity_auth}) == []
      assert :counters.get(requests, 1) == 0
    end
  end

  describe "delays" do
    test "a failed background refresh retries after 30 s, doubling to a 2 minute cap" do
      assert Enum.map(0..4, &ExAws.Config.AuthCache.retry_delay/1) ==
               [30_000, 60_000, 120_000, 120_000, 120_000]
    end

    test "the next refresh is 5 minutes before expiry, but at least 30 s away" do
      assert_in_delta ExAws.Config.AuthCache.refresh_delay(%{expiration: expires_at(480)}),
                      180_000,
                      2_000

      assert ExAws.Config.AuthCache.refresh_delay(%{expiration: expires_at(180)}) == 30_000
      assert ExAws.Config.AuthCache.refresh_delay(%{expiration: "garbage"}) == 30_000
    end
  end

  # Counts the requests it answers.
  defp stub_http(respond) do
    requests = :counters.new(1, [])

    stub(ExAws.Request.HttpMock, :request, fn _method, url, _body, _headers, _opts ->
      :counters.add(requests, 1, 1)
      respond.(url)
    end)

    requests
  end

  defp instance_role_response(url, opts \\ []) do
    if String.ends_with?(url, "/iam/security-credentials/") do
      {:ok, %{status_code: 200, body: "test-role"}}
    else
      body = %{
        "AccessKeyId" => Keyword.get(opts, :key, "AKIDINSTANCE"),
        "SecretAccessKey" => "instance-secret",
        "Token" => "instance-token",
        # 8 minutes: inside the 5-minute lead time plus 3, so the scheduled
        # refresh does not fire during a test.
        "Expiration" =>
          Keyword.get_lazy(opts, :expiration, fn ->
            expires_at(Keyword.get(opts, :expires_in, 480))
          end)
      }

      {:ok, %{status_code: 200, body: Jason.encode!(body)}}
    end
  end

  defp expires_at(seconds) do
    DateTime.utc_now()
    |> DateTime.add(seconds)
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  defp instance_role_config(opts \\ []) do
    ExAws.Config.new(
      :s3,
      [
        http_client: ExAws.Request.HttpMock,
        access_key_id: [:instance_role],
        secret_access_key: [:instance_role]
      ] ++ opts
    )
  end

  defp pod_identity_config() do
    ExAws.Config.new(:s3,
      http_client: ExAws.Request.HttpMock,
      access_key_id: [:pod_identity],
      secret_access_key: [:pod_identity]
    )
  end

  defp timer(key) do
    [{_, timer}] = :ets.lookup(ExAws.Config.AuthCache, {:timer, key})
    timer
  end

  defp run_refresh(cache, key, config, attempt, timer) do
    send(cache, {:refresh, key, config, attempt, timer})
    :sys.get_state(cache)
  end

  # The table is protected: write from the cache process.
  defp put_cached(key, expiration) do
    :sys.replace_state(ExAws.Config.AuthCache, fn ets ->
      [{^key, auth}] = :ets.lookup(ets, key)
      true = :ets.insert(ets, {key, %{auth | expiration: expiration}})
      ets
    end)
  end

  defp age_failure(key, ms) do
    failed_at = System.monotonic_time(:millisecond) - ms
    # The table is protected: write from the cache process.
    :sys.replace_state(ExAws.Config.AuthCache, fn ets ->
      true = :ets.update_element(ets, {:last_failure, key}, {2, failed_at})
      ets
    end)
  end

  # The cache holds credentials and failures from the test; restart it with an empty table.
  defp restart_auth_cache() do
    :ok = Supervisor.terminate_child(ExAws.Supervisor, ExAws.Config.AuthCache)
    {:ok, _pid} = Supervisor.restart_child(ExAws.Supervisor, ExAws.Config.AuthCache)
  end
end
