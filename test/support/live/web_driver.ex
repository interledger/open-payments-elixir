defmodule OpenPayments.Test.Live.WebDriver do
  @moduledoc false
  # A minimal W3C WebDriver client for ChromeDriver, using the SDK's existing Req
  # dependency. It covers only what grant consent needs: navigate, read the URL,
  # find visible elements, type and click. Typed text is never logged or returned.

  @derive {Inspect, only: []}
  defstruct [:port, :os_pid, :base, :session, :watcher]

  @ready_timeout 15_000

  # ChromeDriver ignores its stdin closing and leaves Chrome running when it is
  # killed, so a hard VM exit (Ctrl-C then "a") would orphan both. This wrapper
  # stops Chrome (ChromeDriver's child) and then ChromeDriver when the port's stdin
  # closes or the wrapper gets a signal. It avoids job control, which dash (the
  # /bin/sh on Ubuntu runners) turns off without a terminal. INT is trapped because
  # a non-interactive shell starts background commands with INT ignored.
  @supervise """
  "$0" "$@" </dev/null >/dev/null 2>&1 &
  driver=$!
  stop() { pkill -TERM -P "$driver" 2>/dev/null; kill -TERM "$driver" 2>/dev/null; }
  trap 'stop; exit 0' HUP INT TERM
  read _ignored
  stop
  """

  @doc "Starts ChromeDriver and a fresh headless Chrome session."
  def start! do
    path = chromedriver!()
    driver_port = free_port()

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", @supervise, path, "--port=#{driver_port}", "--log-level=OFF"],
        env: without_live_settings()
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    driver = %__MODULE__{port: port, os_pid: os_pid, base: "http://127.0.0.1:#{driver_port}"}
    # `after` blocks don't run when ExUnit kills a timed-out test, so a watcher
    # ends the browser and ChromeDriver if the calling process dies.
    caller = self()
    driver = %{driver | watcher: spawn(fn -> watch(Process.monitor(caller), driver) end)}

    try do
      await_ready!(driver, System.monotonic_time(:millisecond) + @ready_timeout)
      capabilities = %{"browserName" => "chrome", "goog:chromeOptions" => chrome_options()}

      case call(driver, :post, "/session", %{"capabilities" => %{"alwaysMatch" => capabilities}}) do
        {:ok, %{"sessionId" => session}} ->
          send(driver.watcher, {:session, session})
          %{driver | session: session}

        {:error, reason} ->
          raise "ChromeDriver could not start Chrome: #{reason}"
      end
    rescue
      error ->
        stop(driver)
        reraise error, __STACKTRACE__
    end
  end

  @doc "Ends the browser session and the ChromeDriver process."
  def stop(%__MODULE__{} = driver) do
    send(driver.watcher, :stop)
    shutdown(driver)

    try do
      Port.close(driver.port)
    rescue
      # The port closes by itself once ChromeDriver exits.
      ArgumentError -> :ok
    end

    :ok
  end

  defp watch(ref, driver) do
    receive do
      {:session, session} -> watch(ref, %{driver | session: session})
      :stop -> :ok
      {:DOWN, ^ref, :process, _pid, _reason} -> shutdown(driver)
    end
  end

  # Signals the wrapper, which stops Chrome and ChromeDriver.
  defp shutdown(driver) do
    if driver.session, do: call(driver, :delete, "/session/#{driver.session}")
    System.cmd("kill", ["-TERM", Integer.to_string(driver.os_pid)], stderr_to_stdout: true)
  end

  def navigate!(driver, url), do: session!(driver, :post, "/url", %{"url" => url})

  def current_url(driver) do
    case session(driver, :get, "/url") do
      {:ok, url} when is_binary(url) -> url
      _ -> nil
    end
  end

  @doc "The first displayed and enabled element matching the CSS selector, or nil."
  def find_ready(driver, selector) do
    case session(driver, :post, "/elements", %{"using" => "css selector", "value" => selector}) do
      {:ok, elements} when is_list(elements) ->
        elements |> Enum.map(&element_id/1) |> Enum.find(&ready?(driver, &1))

      _ ->
        nil
    end
  end

  def type!(driver, element, text) do
    session!(driver, :post, "/element/#{element}/clear", %{})
    session!(driver, :post, "/element/#{element}/value", %{"text" => text})
  end

  def click!(driver, element), do: session!(driver, :post, "/element/#{element}/click", %{})

  @doc "The visible text of the page body, or an empty string."
  def page_text(driver) do
    with {:ok, %{} = body} <-
           session(driver, :post, "/element", %{"using" => "css selector", "value" => "body"}),
         {:ok, text} when is_binary(text) <-
           session(driver, :get, "/element/#{element_id(body)}/text") do
      text
    else
      _ -> ""
    end
  end

  @doc "A PNG screenshot of the current page, for local debugging only."
  def screenshot(driver) do
    case session(driver, :get, "/screenshot") do
      {:ok, encoded} when is_binary(encoded) -> Base.decode64(encoded)
      _ -> :error
    end
  end

  defp ready?(driver, element) do
    session(driver, :get, "/element/#{element}/displayed") == {:ok, true} and
      session(driver, :get, "/element/#{element}/enabled") == {:ok, true}
  end

  # A W3C element reference is a single-entry map keyed by the element identifier.
  defp element_id(reference) when is_map(reference),
    do: reference |> Map.values() |> List.first()

  defp session!(driver, method, path, body) do
    case session(driver, method, path, body) do
      {:ok, value} -> value
      {:error, reason} -> raise "WebDriver #{method} #{path_label(path)} failed: #{reason}"
    end
  end

  defp session(driver, method, path, body \\ nil),
    do: call(driver, method, "/session/#{driver.session}" <> path, body)

  defp call(driver, method, path, body \\ nil, timeout \\ 60_000) do
    options = [method: method, url: driver.base <> path, retry: false, receive_timeout: timeout]
    options = if body, do: Keyword.put(options, :json, body), else: options

    case Req.request(options) do
      {:ok, %{status: 200, body: %{"value" => value}}} ->
        {:ok, value}

      {:ok, %{status: status, body: %{"value" => %{"error" => error}}}} ->
        {:error, "#{status} #{error}"}

      {:ok, %{status: status}} ->
        {:error, "status #{status}"}

      {:error, exception} ->
        {:error, exception.__struct__ |> Module.split() |> List.last()}
    end
  end

  # Element IDs are opaque; keep only the command name in diagnostics.
  defp path_label(path), do: path |> String.split("/") |> List.last()

  # Each status request gets only the time left, so a hung driver can't outlast
  # the deadline.
  defp await_ready!(driver, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: raise("ChromeDriver did not become ready")

    case call(driver, :get, "/status", nil, remaining) do
      {:ok, %{"ready" => true}} ->
        :ok

      _ ->
        Process.sleep(100)
        await_ready!(driver, deadline)
    end
  end

  defp chrome_options do
    args =
      if System.get_env("OP_BROWSER_HEADFUL") in [nil, "", "0", "false"],
        do: ["--headless=new"],
        else: []

    # Chrome keeps its sandbox everywhere, GitHub's Ubuntu runners included.
    options = %{"args" => args ++ ["--disable-dev-shm-usage", "--window-size=1280,1024"]}

    case System.get_env("OP_CHROME_BINARY") do
      binary when binary in [nil, ""] -> options
      binary -> Map.put(options, "binary", binary)
    end
  end

  # Unsets every OP_* variable for ChromeDriver and Chrome: the browser needs none of
  # them, and the signing key and Test Wallet password stay in the test VM.
  @doc false
  def without_live_settings(env \\ System.get_env()) do
    for {name, _value} <- env,
        String.starts_with?(name, "OP_"),
        do: {String.to_charlist(name), false}
  end

  defp chromedriver! do
    candidates = [
      System.get_env("OP_CHROMEDRIVER"),
      System.get_env("CHROMEWEBDRIVER") &&
        Path.join(System.get_env("CHROMEWEBDRIVER"), "chromedriver"),
      System.find_executable("chromedriver")
    ]

    path =
      Enum.find(candidates, &(is_binary(&1) and &1 != "" and File.regular?(&1))) ||
        raise "ChromeDriver not found: install it, put it on PATH or set OP_CHROMEDRIVER"

    # The launcher shell searches PATH for a bare name, so launch the file checked.
    Path.expand(path)
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
