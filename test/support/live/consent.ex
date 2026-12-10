defmodule OpenPayments.Test.Live.Consent do
  @moduledoc false
  # Interactive grant consent on the Interledger Test Wallet in headless Chrome.
  #
  # A loopback listener owns the finish URI's port, so the provider's redirect
  # lands on this process rather than on anything else listening locally. The
  # browser loop logs in with the sender's Test Wallet account, clicks accept and
  # returns the once-decoded callback parameters for hash verification.
  #
  # Selectors follow the Test Wallet UI also driven by the Go SDK (go-rod) and the
  # Python SDK (Selenium): an email/password login form, then a consent page
  # with `button[aria-label="accept"]`.

  import ExUnit.Assertions

  alias OpenPayments.Test.Live.WebDriver

  @email "input[type='email'], input[name='email']"
  @password "input[type='password'], input[name='password']"
  @login "button[aria-label='login'], button[type='submit']"
  @accept "button[aria-label='accept']"
  @timeout 120_000
  @poll 250

  @doc "Starts a loopback callback listener; returns its finish URI and a stop function."
  def listen do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(socket)
    acceptor = spawn(fn -> accept(socket) end)
    :ok = :gen_tcp.controlling_process(socket, acceptor)

    stop = fn ->
      Process.exit(acceptor, :kill)
      :gen_tcp.close(socket)
    end

    {"http://localhost:#{port}/open-payments/callback", stop}
  end

  @doc """
  Opens the consent redirect, logs in, accepts and returns
  `%{"interact_ref" => ref, "hash" => hash}` from the finish redirect.
  """
  def approve!(redirect, finish_uri, login, password) do
    driver = WebDriver.start!()

    try do
      WebDriver.navigate!(driver, redirect)
      deadline = System.monotonic_time(:millisecond) + @timeout
      loop(driver, finish_uri, {login, password}, deadline, %{login: false, accept: false})
    rescue
      error ->
        debug_screenshot(driver)
        reraise error, __STACKTRACE__
    after
      WebDriver.stop(driver)
    end
  end

  @doc "Extracts callback parameters when `url` is the expected finish URI."
  def callback(url, finish_uri) when is_binary(url) do
    actual = URI.parse(url)
    expected = URI.parse(finish_uri)

    if {actual.scheme, actual.host, actual.port, actual.path} ==
         {expected.scheme, expected.host, expected.port, expected.path} and
         is_binary(actual.query) do
      # RFC 3986 decoding keeps a literal "+" in a Base64 hash.
      params = URI.decode_query(actual.query, %{}, :rfc3986)

      if params["result"] == "grant_rejected", do: flunk("The provider reported consent rejected")
      Map.take(params, ["interact_ref", "hash"])
    end
  end

  def callback(_url, _finish_uri), do: nil

  defp loop(driver, finish_uri, credentials, deadline, state) do
    case callback(WebDriver.current_url(driver), finish_uri) do
      %{"interact_ref" => ref, "hash" => hash} = params when ref != "" and hash != "" ->
        params

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk(
            "Timed out waiting for the consent callback " <>
              "(login submitted: #{state.login}, accept clicked: #{state.accept})"
          )
        end

        state = state |> maybe_login(driver, credentials) |> maybe_accept(driver)
        Process.sleep(@poll)
        loop(driver, finish_uri, credentials, deadline, state)
    end
  end

  defp maybe_login(%{login: true} = state, _driver, _credentials), do: state

  defp maybe_login(state, driver, {login, password}) do
    with email when is_binary(email) <- WebDriver.find_ready(driver, @email),
         secret when is_binary(secret) <- WebDriver.find_ready(driver, @password),
         submit when is_binary(submit) <- WebDriver.find_ready(driver, @login) do
      WebDriver.type!(driver, email, login)
      WebDriver.type!(driver, secret, password)
      WebDriver.click!(driver, submit)
      %{state | login: true}
    else
      _ -> state
    end
  end

  defp maybe_accept(%{accept: true} = state, _driver), do: state

  defp maybe_accept(state, driver) do
    case WebDriver.find_ready(driver, @accept) do
      nil ->
        state

      button ->
        WebDriver.click!(driver, button)
        %{state | accept: true}
    end
  end

  # Only on request, because the page can show account details.
  defp debug_screenshot(driver) do
    with directory when directory not in [nil, ""] <- System.get_env("OP_LIVE_DEBUG_DIR"),
         {:ok, png} <- WebDriver.screenshot(driver) do
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "consent-failure.png"), png)
    end
  end

  defp accept(socket) do
    case :gen_tcp.accept(socket) do
      {:ok, connection} ->
        _ = :gen_tcp.recv(connection, 0, 5_000)
        body = "Open Payments consent received. You can close this window."

        :gen_tcp.send(
          connection,
          "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: #{byte_size(body)}\r\n" <>
            "connection: close\r\n\r\n" <> body
        )

        :gen_tcp.close(connection)
        accept(socket)

      {:error, _reason} ->
        :ok
    end
  end
end
