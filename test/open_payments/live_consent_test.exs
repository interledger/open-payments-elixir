defmodule OpenPayments.LiveConsentTest do
  use ExUnit.Case, async: true

  alias OpenPayments.Test.Live.{Consent, WebDriver}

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

  test "a visible sign-in error is recognised and names the settings to check" do
    for text <- [
          "Welcome\nLogin\nInvalid credentials.\nE-mail",
          "Invalid email or password",
          "Incorrect password",
          "Too many attempts, try later",
          "Your account is locked"
        ] do
      message = Consent.sign_in_failure(text)
      assert message =~ "rejected the sign-in"
      assert message =~ "OP_SENDER_PASSWORD"
    end

    assert is_nil(Consent.sign_in_failure("Welcome\nLogin\nE-mail\nPassword"))
    assert is_nil(Consent.sign_in_failure("Accept the grant request from euroi?"))
  end

  test "the browser processes are started without any OP_ settings" do
    env = %{
      "OP_PRIVATE_KEY" => "key",
      "OP_SENDER_PASSWORD" => "secret",
      "PATH" => "/usr/bin",
      "HOME" => "/home/x"
    }

    assert Enum.sort(WebDriver.without_live_settings(env)) ==
             [{~c"OP_PRIVATE_KEY", false}, {~c"OP_SENDER_PASSWORD", false}]
  end

  test "credentials and approval stay on the consent redirect's site" do
    redirect = "https://auth.interledger-test.dev/interact/abc/def?clientName=x"

    for url <- [
          "https://wallet.interledger-test.dev/auth/login?callbackUrl=x",
          "https://WALLET.Interledger-Test.dev/grant-interactions",
          "https://auth.interledger-test.dev/interact/abc/def"
        ] do
      assert Consent.same_site?(url, redirect)
    end

    for url <- [
          "http://wallet.interledger-test.dev/auth/login",
          "https://wallet.interledger-test.dev.attacker.example/auth/login",
          "https://interledger-test.dev.example/login",
          "http://localhost:4000/open-payments/callback",
          "data:text/html,<form>",
          nil
        ] do
      refute Consent.same_site?(url, redirect)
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

  test "the listener closes when the test process that opened it exits" do
    parent = self()

    owner =
      spawn(fn ->
        {finish_uri, _stop} = Consent.listen()
        send(parent, {:port, URI.parse(finish_uri).port})
        receive do: (:exit -> :ok)
      end)

    assert_receive {:port, port}
    assert {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [], 1_000)
    :gen_tcp.close(socket)
    send(owner, :exit)
    assert eventually_closed?(port)
  end

  # The freed port may be reused at once by another async test's server, so only
  # our listener's own response counts as "still listening".
  defp eventually_closed?(port, attempts \\ 100) do
    cond do
      not listener_answers?(port) ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually_closed?(port, attempts - 1)
    end
  end

  defp listener_answers?(port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 500) do
      {:ok, socket} ->
        try do
          request = "GET /open-payments/callback HTTP/1.1\r\nhost: localhost\r\n\r\n"

          with :ok <- :gen_tcp.send(socket, request),
               {:ok, data} <- :gen_tcp.recv(socket, 0, 1_000) do
            data =~ "Open Payments consent received"
          else
            _ -> false
          end
        after
          :gen_tcp.close(socket)
        end

      {:error, _reason} ->
        false
    end
  end
end
