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

    test "a failed refresh raises in the caller and leaves the cache running" do
      stub(ExAws.Request.HttpMock, :request, fn _method, _url, _body, _headers, _opts ->
        {:ok, %{status_code: 500, body: ""}}
      end)

      cache = Process.whereis(ExAws.Config.AuthCache)

      # More failures than ExAws.Supervisor's restart intensity allows.
      for _attempt <- 1..5 do
        assert_raise RuntimeError, ~r/Instance Meta Error: HTTP response status code 500/, fn ->
          ExAws.Config.new(:s3,
            http_client: ExAws.Request.HttpMock,
            access_key_id: [:instance_role],
            secret_access_key: [:instance_role]
          )
        end
      end

      assert Process.whereis(ExAws.Config.AuthCache) == cache
    end

    test "a failed background refresh logs, leaves the cache running and keeps the cached credentials" do
      on_exit(&restart_auth_cache/0)

      stub(ExAws.Request.HttpMock, :request, fn :get, url, _body, _headers, _opts ->
        if String.ends_with?(url, "/iam/security-credentials/") do
          {:ok, %{status_code: 200, body: "test-role"}}
        else
          {:ok, %{status_code: 200, body: Jason.encode!(instance_credentials())}}
        end
      end)

      config = instance_role_config()
      assert config.access_key_id == "AKIDINSTANCE"
      cache = Process.whereis(ExAws.Config.AuthCache)
      cached = :ets.lookup(ExAws.Config.AuthCache, :aws_instance_auth)

      stub(ExAws.Request.HttpMock, :request, fn _method, _url, _body, _headers, _opts ->
        {:ok, %{status_code: 500, body: ""}}
      end)

      log =
        capture_log(fn ->
          send(cache, {:refresh, :aws_instance_auth, config})
          :sys.get_state(cache)
        end)

      assert log =~ "Failed to refresh AWS credentials"
      assert log =~ "Instance Meta Error: HTTP response status code 500"
      assert Process.whereis(ExAws.Config.AuthCache) == cache
      assert :ets.lookup(ExAws.Config.AuthCache, :aws_instance_auth) == cached
    end
  end

  describe "pod identity" do
    setup :set_mox_global

    setup do
      token_file = Path.join(System.tmp_dir!(), "ex_aws_pod_identity_token")
      File.write!(token_file, "pod-token")
      System.put_env("AWS_CONTAINER_CREDENTIALS_FULL_URI", "http://169.254.170.23/v1/credentials")
      System.put_env("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE", token_file)

      on_exit(fn ->
        System.delete_env("AWS_CONTAINER_CREDENTIALS_FULL_URI")
        System.delete_env("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE")
        File.rm(token_file)
      end)
    end

    test "a failed refresh raises in the caller and leaves the cache running" do
      stub(ExAws.Request.HttpMock, :request, fn _method, _url, _body, _headers, _opts ->
        {:ok, %{status_code: 500, body: "unavailable"}}
      end)

      cache = Process.whereis(ExAws.Config.AuthCache)

      for _attempt <- 1..5 do
        assert_raise RuntimeError, ~r/Pod Identity Error: "HTTP 500: unavailable"/, fn ->
          ExAws.Config.new(:s3,
            http_client: ExAws.Request.HttpMock,
            access_key_id: [:pod_identity],
            secret_access_key: [:pod_identity]
          )
        end
      end

      assert Process.whereis(ExAws.Config.AuthCache) == cache
    end
  end

  # Expiring in 8 minutes: inside the 5-minute refresh lead time plus 3 minutes, so the
  # scheduled refresh doesn't fire during the test but a sent one fetches again.
  defp instance_credentials() do
    %{
      "AccessKeyId" => "AKIDINSTANCE",
      "SecretAccessKey" => "instance-secret",
      "Token" => "instance-token",
      "Expiration" =>
        DateTime.utc_now()
        |> DateTime.add(480)
        |> DateTime.truncate(:second)
        |> DateTime.to_iso8601()
    }
  end

  defp instance_role_config() do
    ExAws.Config.new(:s3,
      http_client: ExAws.Request.HttpMock,
      access_key_id: [:instance_role],
      secret_access_key: [:instance_role]
    )
  end

  # The cache holds credentials from the test; restart it with an empty table.
  defp restart_auth_cache() do
    :ok = Supervisor.terminate_child(ExAws.Supervisor, ExAws.Config.AuthCache)
    {:ok, _pid} = Supervisor.restart_child(ExAws.Supervisor, ExAws.Config.AuthCache)
  end
end
