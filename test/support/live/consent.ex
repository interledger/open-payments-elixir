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
  # Retry a login or accept click that left the page unchanged, e.g. a click that
  # landed before the page finished hydrating. Login is capped, a visible sign-in
  # error stops at once, and after one failed sign-in the rest of the run makes no
  # further attempts, so wrong credentials can't lock the account.
  @retry_after 5_000
  @max_logins 3
  @login_errors ~r/invalid (credentials|e-?mail|password|login)|incorrect (credentials|e-?mail|password)|wrong (e-?mail|password)|too many (attempts|requests)|account (is )?locked/i
  @sign_in_failed {__MODULE__, :sign_in_failed}

  @doc "Starts a loopback callback listener; returns its finish URI and a stop function."
  def listen do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(socket)
    caller = self()
    acceptor = spawn(fn -> serve(socket, Process.monitor(caller)) end)
    :ok = :gen_tcp.controlling_process(socket, acceptor)
    {"http://localhost:#{port}/open-payments/callback", fn -> send(acceptor, :stop) end}
  end

  @doc """
  Opens the consent redirect, logs in, accepts and returns
  `%{"interact_ref" => ref, "hash" => hash}` from the finish redirect.
  """
  def approve!(redirect, finish_uri, login, password) do
    with reason when is_binary(reason) <- :persistent_term.get(@sign_in_failed, nil) do
      flunk("Consent not attempted, a sign-in earlier in this run failed: " <> reason)
    end

    driver = WebDriver.start!()

    try do
      WebDriver.navigate!(driver, redirect)
      deadline = System.monotonic_time(:millisecond) + @timeout
      state = %{login: nil, logins: 0, accept: nil, redirect: redirect}
      loop(driver, finish_uri, {login, password}, deadline, state)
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

  @doc """
  Whether `url` is on the same site as the consent `redirect`: the same scheme and
  the same last two host labels (e.g. `auth.` and `wallet.interledger-test.dev`).
  Credentials are typed and consent is accepted only on that site.
  """
  def same_site?(url, redirect) when is_binary(url) and is_binary(redirect) do
    actual = URI.parse(url)
    expected = URI.parse(redirect)

    actual.scheme == expected.scheme and is_binary(actual.host) and is_binary(expected.host) and
      site(actual.host) == site(expected.host)
  end

  def same_site?(_url, _redirect), do: false

  defp site(host), do: host |> String.downcase() |> String.split(".") |> Enum.take(-2)

  defp loop(driver, finish_uri, credentials, deadline, state) do
    url = WebDriver.current_url(driver)

    case callback(url, finish_uri) do
      %{"interact_ref" => ref, "hash" => hash} = params when ref != "" and hash != "" ->
        params

      _ ->
        on_site = same_site?(url, state.redirect)

        if System.monotonic_time(:millisecond) > deadline do
          flunk(
            "Timed out waiting for the consent callback " <>
              "(on the provider's site: #{on_site}, login submitted: #{not is_nil(state.login)}, " <>
              "accept clicked: #{not is_nil(state.accept)})"
          )
        end

        # Off the provider's site nothing is typed or clicked; the loop just waits.
        state =
          if on_site,
            do: state |> maybe_login(driver, credentials) |> maybe_accept(driver),
            else: state

        Process.sleep(@poll)
        loop(driver, finish_uri, credentials, deadline, state)
    end
  end

  @doc "A failure message when page text shows the Test Wallet rejected the sign-in, else nil."
  def sign_in_failure(page_text) do
    case Regex.run(@login_errors, page_text) do
      [error | _] ->
        "The Test Wallet rejected the sign-in (#{error}). Check OP_SENDER_LOGIN and " <>
          "OP_SENDER_PASSWORD; in a sourced env file, single-quote a password with $, !, \\, # or quotes"

      nil ->
        nil
    end
  end

  defp maybe_login(state, driver, credentials) do
    with true <- is_integer(state.login),
         failure when is_binary(failure) <- sign_in_failure(WebDriver.page_text(driver)) do
      give_up!(failure)
    end

    cond do
      not due?(state.login) ->
        state

      state.logins >= @max_logins and is_binary(WebDriver.find_ready(driver, @email)) ->
        give_up!(
          "The Test Wallet login form was still shown after #{@max_logins} sign-in attempts"
        )

      true ->
        submit_login(state, driver, credentials)
    end
  end

  defp submit_login(state, driver, {login, password}) do
    with email when is_binary(email) <- WebDriver.find_ready(driver, @email),
         secret when is_binary(secret) <- WebDriver.find_ready(driver, @password),
         submit when is_binary(submit) <- WebDriver.find_ready(driver, @login),
         :ok <-
           attempt(fn ->
             WebDriver.type!(driver, email, login)
             WebDriver.type!(driver, secret, password)
           end) do
      # Counted before clicking: a click that reports an error may still have
      # reached the page, and it must count toward the retry delay and the cap.
      _ = attempt(fn -> WebDriver.click!(driver, submit) end)
      %{state | login: now(), logins: state.logins + 1}
    else
      _ -> state
    end
  end

  defp maybe_accept(state, driver) do
    with true <- due?(state.accept),
         button when is_binary(button) <- WebDriver.find_ready(driver, @accept),
         :ok <- attempt(fn -> WebDriver.click!(driver, button) end) do
      %{state | accept: now()}
    else
      _ -> state
    end
  end

  # Remembered for the rest of the VM's run, so later consents don't sign in again.
  defp give_up!(message) do
    :persistent_term.put(@sign_in_failed, message)
    flunk(message)
  end

  defp due?(nil), do: true
  defp due?(attempted_at), do: now() - attempted_at >= @retry_after

  # Stale or intercepted elements are retried on the next poll.
  defp attempt(action) do
    action.()
    :ok
  rescue
    RuntimeError -> :error
  end

  defp now, do: System.monotonic_time(:millisecond)

  # Only on request, because the page can show account details.
  defp debug_screenshot(driver) do
    with directory when directory not in [nil, ""] <- System.get_env("OP_LIVE_DEBUG_DIR"),
         {:ok, png} <- WebDriver.screenshot(driver) do
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "consent-failure.png"), png)
    end
  end

  # Serves until stopped or until the test process exits.
  defp serve(socket, ref) do
    receive do
      :stop -> :gen_tcp.close(socket)
      {:DOWN, ^ref, :process, _pid, _reason} -> :gen_tcp.close(socket)
    after
      0 ->
        case :gen_tcp.accept(socket, 200) do
          {:ok, connection} ->
            respond(connection)
            serve(socket, ref)

          {:error, :timeout} ->
            serve(socket, ref)

          {:error, _reason} ->
            :ok
        end
    end
  end

  defp respond(connection) do
    _ = :gen_tcp.recv(connection, 0, 5_000)
    body = "Open Payments consent received. You can close this window."

    :gen_tcp.send(
      connection,
      "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: #{byte_size(body)}\r\n" <>
        "connection: close\r\n\r\n" <> body
    )

    :gen_tcp.close(connection)
  end
end
