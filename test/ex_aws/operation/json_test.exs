defmodule ExAws.Operation.JSONTest do
  use ExUnit.Case, async: true

  import Mox

  setup :verify_on_exit!

  @config [
    http_client: ExAws.Request.HttpMock,
    access_key_id: "AKIAIOSFODNN7EXAMPLE",
    secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    region: "us-east-1"
  ]

  # An empty x-amz-content-sha256 header used to be added to, and signed with,
  # every request. Some services (e.g. geo-places) answer that with a signature
  # mismatch error.
  test "does not send or sign an empty x-amz-content-sha256 header" do
    op = %ExAws.Operation.JSON{
      http_method: :post,
      service: :places_v2,
      path: "/v2/autocomplete",
      data: %{"QueryText" => "Canberra"},
      headers: [{"content-type", "application/json"}]
    }

    expect(ExAws.Request.HttpMock, :request, fn :post, url, body, headers, _opts ->
      headers = Map.new(headers)

      assert url == "https://places.geo.us-east-1.amazonaws.com/v2/autocomplete"
      assert body == ~s({"QueryText":"Canberra"})
      assert headers["content-type"] == "application/json"
      refute Map.has_key?(headers, "x-amz-content-sha256")
      assert headers["Authorization"] =~ "SignedHeaders=content-type;host;x-amz-date,"

      {:ok, %{status_code: 200, headers: [], body: ~s({"ResultItems":[]})}}
    end)

    assert ExAws.request(op, @config) == {:ok, %{"ResultItems" => []}}
  end
end
