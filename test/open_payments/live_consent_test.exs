defmodule OpenPayments.LiveConsentTest do
  use ExUnit.Case, async: true

  alias OpenPayments.Test.Live.Consent

  @finish "http://localhost:4567/open-payments/callback"

  test "extracts once-decoded callback parameters from the finish URI" do
    url = @finish <> "?hash=ab%2Bcd%2F%3D&interact_ref=ref-1&extra=1"
    assert Consent.callback(url, @finish) == %{"hash" => "ab+cd/=", "interact_ref" => "ref-1"}
  end

  test "keeps a literal plus sign in a Base64 hash" do
    assert %{"hash" => "a+b="} =
             Consent.callback(@finish <> "?hash=a+b%3D&interact_ref=r", @finish)
  end

  test "ignores provider pages and other local URLs" do
    for url <- [
          nil,
          "https://wallet.example.com/grant-interactions?interactId=1",
          "http://localhost:4568/open-payments/callback?hash=h&interact_ref=r",
          "http://localhost:4567/elsewhere?hash=h&interact_ref=r",
          "https://localhost:4567/open-payments/callback?hash=h&interact_ref=r",
          @finish
        ] do
      assert is_nil(Consent.callback(url, @finish))
    end
  end

  test "fails on a rejected grant" do
    assert_raise ExUnit.AssertionError, ~r/rejected/, fn ->
      Consent.callback(@finish <> "?result=grant_rejected", @finish)
    end
  end

  test "the loopback listener owns the finish URI's port and answers the redirect" do
    {finish_uri, stop} = Consent.listen()

    try do
      %URI{scheme: "http", host: "localhost", port: port, path: "/open-payments/callback"} =
        URI.parse(finish_uri)

      response = Req.get!("http://127.0.0.1:#{port}/open-payments/callback?hash=h", retry: false)
      assert response.status == 200
      assert response.body =~ "consent received"
    after
      stop.()
    end
  end
end
