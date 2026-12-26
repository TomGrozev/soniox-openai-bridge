defmodule SonioxOpenaiBridge.RealtimeTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  require Logger

  alias SonioxOpenaiBridge.{Config, FakeOmnio, FakeSoniox, LogFormatter, RealtimeClient}
  alias SonioxOpenaiBridge.Realtime.Admission

  @app :soniox_openai_bridge
  @call_registry SonioxOpenaiBridge.Realtime.CallRegistry
  @default_max_call_duration_ms 7_200_000

  setup do
    original_config = Application.fetch_env!(@app, Config)
    original_max_call_duration_ms = Application.get_env(@app, :max_call_duration_ms)

    on_exit(fn ->
      Application.put_env(@app, Config, original_config)
      restore_env(:max_call_duration_ms, original_max_call_duration_ms)
    end)

    :ok
  end

  test "client receives session.created then session.updated and Omnio receives create" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client(model: "gpt-4o-realtime-preview")

    assert_receive {:realtime_client, ^client, {:text, session_created}}, 2_000
    assert session_created["type"] == "session.created"
    assert session_created["session"]["model"] == "gpt-4o-realtime-preview"

    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    session = %{
      "instructions" => "Be concise.",
      "tools" => [
        %{
          "type" => "function",
          "name" => "generate_chat_completion",
          "parameters" => %{"type" => "object"}
        }
      ],
      "audio" => %{"output" => %{"voice" => "Emma"}}
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], create_json}, 2_000
    create = JSON.decode!(create_json)

    assert create["type"] == "create"
    assert create["model"] == "omnio-v1"
    assert create["instructions"] == "Be concise."

    assert create["tools"] == [
             %{
               "type" => "function",
               "name" => "generate_chat_completion",
               "parameters" => %{"type" => "object"},
               "timeout_seconds" => 600
             }
           ]

    assert create["voice"] == "Emma"
    assert create["opening"] == %{"mode" => "user"}
    assert create["input_audio_format"] == "pcm_s16le"
    assert create["input_sample_rate"] == 24_000
    assert create["output_audio_format"] == "pcm_s16le"
    assert create["output_sample_rate"] == 24_000
    assert create["max_duration_ms"] == @default_max_call_duration_ms
    refute Map.has_key?(create, "tool_choice")

    send(omnio, {:fake_send, %{"type" => "interaction_ready"}})

    assert_receive {:realtime_client, ^client, {:text, session_updated}}, 2_000
    assert session_updated["type"] == "session.updated"
    assert session_updated["session"] == session
  end

  test "a custom model query parameter is passed to Omnio create" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client(model: "omnio-v2")

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"} = created}},
                   2_000

    assert created["session"]["model"] == "omnio-v2"
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    assert :ok =
             RealtimeClient.send_event(client, %{
               "type" => "session.update",
               "session" => %{"instructions" => "Hello", "tools" => []}
             })

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], create_json}, 2_000
    assert JSON.decode!(create_json)["model"] == "omnio-v2"
  end

  test "an unknown voice falls back to config.omnio_voice" do
    enable_realtime(voice: "Maya")
    _fake = start_fake_omnio()
    client = connect_client()

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    session = %{
      "instructions" => "Hello",
      "tools" => [],
      "audio" => %{"output" => %{"voice" => "marin"}}
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], create_json}, 2_000
    assert JSON.decode!(create_json)["voice"] == "Maya"
  end

  test "a known Omnio voice passes through unchanged" do
    enable_realtime(voice: "Maya")
    _fake = start_fake_omnio()
    client = connect_client()

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    session = %{
      "instructions" => "Hello",
      "tools" => [],
      "audio" => %{"output" => %{"voice" => "Emma"}}
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], create_json}, 2_000
    assert JSON.decode!(create_json)["voice"] == "Emma"
  end

  test "unsupported PCM16 format returns a non-fatal error and the call continues" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    bad_session = %{
      "instructions" => "Hello",
      "tools" => [],
      "audio" => %{
        "input" => %{"format" => %{"type" => "audio/pcm", "rate" => 48_000}},
        "output" => %{"format" => %{"type" => "audio/pcm", "rate" => 24_000}}
      }
    }

    assert :ok =
             RealtimeClient.send_event(client, %{
               "type" => "session.update",
               "session" => bad_session
             })

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
    assert error["error"]["code"] == "unsupported_audio_format"
    refute_receive {:fake_omnio_websocket_frame, ^omnio, _, _}, 200

    good_session = %{
      "instructions" => "Hello",
      "tools" => [],
      "audio" => %{
        "input" => %{"format" => %{"type" => "audio/pcm", "rate" => 24_000}},
        "output" => %{"format" => %{"type" => "audio/pcm", "rate" => 24_000}}
      }
    }

    assert :ok =
             RealtimeClient.send_event(client, %{
               "type" => "session.update",
               "session" => good_session
             })

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], create_json}, 2_000
    assert JSON.decode!(create_json)["type"] == "create"

    send(omnio, {:fake_send, %{"type" => "interaction_ready"}})
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.updated"}}}, 2_000
  end

  test "a non-map session.update is rejected and the call stays alive" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    assert :ok =
             RealtimeClient.send_event(client, %{
               "type" => "session.update",
               "session" => "not a map"
             })

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
    assert error["error"]["code"] == "invalid_session_update"
    refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _create}, 200

    session = %{
      "instructions" => "Hello",
      "tools" => [],
      "audio" => %{"output" => %{"voice" => "Emma"}}
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], create_json}, 2_000
    assert JSON.decode!(create_json)["type"] == "create"

    send(omnio, {:fake_send, %{"type" => "interaction_ready"}})
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.updated"}}}, 2_000
    refute_receive {:realtime_client, ^client, {:close, _, _}}, 150
  end

  test "a second session.update returns a non-fatal error and the call continues" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    session = %{
      "instructions" => "first",
      "tools" => [],
      "audio" => %{"output" => %{"voice" => "Emma"}}
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _create_json}, 2_000

    assert :ok =
             RealtimeClient.send_event(client, %{
               "type" => "session.update",
               "session" => %{"instructions" => "second", "tools" => []}
             })

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
    assert error["error"]["code"] == "session_already_configured"

    send(omnio, {:fake_send, %{"type" => "interaction_ready"}})

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.updated"} = updated}},
                   2_000

    assert updated["session"] == session
    refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _second_create}, 200
  end

  test "fatal Omnio error sends exactly one error event and closes with 1000" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()
    omnio = await_ready(client)

    send(omnio, {:fake_send, %{"type" => "error", "message" => "boom"}})

    assert_single_error_and_close(client)
  end

  test "instructions plus tools over 32000 characters sends one error and closes" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    session = %{
      "instructions" => String.duplicate("a", 20_000),
      "tools" => [
        %{
          "type" => "function",
          "name" => "x",
          "description" => String.duplicate("b", 12_001)
        }
      ]
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_single_error_and_close(client)
    refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _create}, 200
  end

  test "the max call duration timer sends one error and closes" do
    enable_realtime()
    Application.put_env(@app, :max_call_duration_ms, 50)
    _fake = start_fake_omnio()
    client = connect_client()
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000

    assert_single_error_and_close(client)
  end

  test "an outbound client push over 512 KiB sends one error and closes" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    session = %{
      "instructions" => "small",
      "tools" => [],
      "extra" => String.duplicate("x", 512 * 1024 + 100)
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _create_json}, 2_000
    send(omnio, {:fake_send, %{"type" => "interaction_ready"}})

    assert_single_error_and_close(client)
  end

  test "batched client errors flush as separate errors without tripping the client backlog" do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()
    omnio = await_ready(client)
    send(omnio, {:fake_send, %{"type" => "interaction_ready"}})
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.updated"}}}, 2_000

    events = for _ <- 1..3_600, do: %{"type" => "session.update"}
    assert :ok = RealtimeClient.send_batch(client, events)

    errors = collect_error_events(client, [])
    assert length(errors) >= 2
    assert Enum.all?(errors, &(&1["error"]["code"] == "session_already_configured"))
    refute Enum.any?(errors, &(&1["error"]["code"] == "client_backlog_exceeded"))
    refute_receive {:realtime_client, ^client, {:close, _, _}}, 200
  end

  test "start and end logs carry call_id and end reason and telemetry fires" do
    enable_realtime()
    attach_call_telemetry()
    path = attach_log_file()
    _fake = start_fake_omnio()
    client = connect_client(model: "realtime-model")

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    session = %{
      "instructions" => "TOP SECRET INSTRUCTIONS",
      "tools" => [],
      "audio" => %{"output" => %{"voice" => "Emma"}}
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _create_json}, 2_000
    send(omnio, {:fake_send, %{"type" => "error"}})

    assert_single_error_and_close(client)

    assert_receive {:telemetry_event, [:soniox_openai_bridge, :call, :active], %{delta: 1}, %{}},
                   2_000

    assert_receive {:telemetry_event, [:soniox_openai_bridge, :call, :ended],
                    %{count: 1, duration: duration}, %{reason: "omnio_error"}},
                   2_000

    assert is_integer(duration) and duration >= 0

    assert_receive {:telemetry_event, [:soniox_openai_bridge, :call, :active], %{delta: -1}, %{}},
                   2_000

    Logger.flush()
    raw_log = File.read!(path)
    refute raw_log =~ "TOP SECRET INSTRUCTIONS"

    entries = parse_log(raw_log)
    start = Enum.find(entries, &(&1["message"] == "call started"))
    ending = Enum.find(entries, &(&1["message"] == "call ended"))

    assert start["metadata"]["call_id"]
    assert start["metadata"]["call_id"] == ending["metadata"]["call_id"]
    assert start["metadata"]["endpoint"] == "/v1/realtime"
    assert start["metadata"]["model"] == "realtime-model"
    assert start["metadata"]["voice"] == "Emma"
    assert ending["metadata"]["endpoint"] == "/v1/realtime"
    assert ending["metadata"]["reason"] == "omnio_error"
    assert is_integer(ending["metadata"]["duration_ms"])
    assert ending["metadata"]["input_audio_seconds"] == 0.0
    assert ending["metadata"]["output_audio_seconds"] == 0.0
    assert ending["metadata"]["tool_count"] == 0
  end

  test "call end log carries audio seconds and tool call count" do
    enable_realtime()
    path = attach_log_file()
    _fake = start_fake_omnio()
    client = connect_client()
    omnio = await_ready(client)

    input_pcm = :binary.copy(<<1, 2>>, 480)

    assert :ok =
             RealtimeClient.send_event(client, %{
               "type" => "input_audio_buffer.append",
               "audio" => Base.encode64(input_pcm)
             })

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :binary], ^input_pcm}, 2_000

    output_audio = :binary.copy(<<3, 4>>, 1_200)
    send(omnio, {:fake_send, %{"type" => "agent_output_start", "output_index" => 0}})
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "response.created"}}}, 2_000

    assert_receive {:realtime_client, ^client,
                    {:text, %{"type" => "response.output_item.added"}}},
                   2_000

    send(
      omnio,
      {:fake_send,
       %{
         "type" => "agent_output_audio",
         "output_index" => 0,
         "audio" => Base.encode64(output_audio)
       }}
    )

    assert_receive {:realtime_client, ^client,
                    {:text, %{"type" => "response.output_audio.delta"}}},
                   2_000

    send(
      omnio,
      {:fake_send,
       %{
         "type" => "tool_call",
         "call_id" => "call_usage",
         "name" => "generate_chat_completion",
         "arguments" => ~s({"prompt":"hi"})
       }}
    )

    for type <- [
          "response.created",
          "response.output_item.added",
          "response.function_call_arguments.delta",
          "response.function_call_arguments.done",
          "response.output_item.done"
        ] do
      assert_receive {:realtime_client, ^client, {:text, %{"type" => ^type}}}, 2_000
    end

    send(omnio, {:fake_send, %{"type" => "error"}})
    assert_single_error_and_close(client)

    Logger.flush()
    entries = parse_log(File.read!(path))
    ending = Enum.find(entries, &(&1["message"] == "call ended"))

    assert ending["metadata"]["endpoint"] == "/v1/realtime"
    assert ending["metadata"]["input_audio_seconds"] == 0.02
    assert ending["metadata"]["output_audio_seconds"] == 0.05
    assert ending["metadata"]["tool_count"] == 1
  end

  test "without an Omnio key realtime is refused while healthz and speech answer" do
    original_config = Application.fetch_env!(@app, Config)
    Application.put_env(@app, Config, %{original_config | omnio_api_key: nil})

    bridge_url = "http://127.0.0.1:#{original_config.listen_port}"

    assert {:error, {:http_status, 503, _headers, body}} = RealtimeClient.connect()
    assert %{"error" => %{"type" => "bridge_error"}} = JSON.decode!(body)

    assert %Req.Response{status: 200} =
             Req.get!(bridge_url <> "/healthz", retry: false, decode_body: false)

    fake = FakeSoniox.start(http: &catalog_http/1)
    on_exit(fn -> FakeSoniox.stop(fake) end)

    assert %Req.Response{status: 200} =
             Req.get!(bridge_url <> "/v1/audio/models", retry: false, decode_body: false)
  end

  test "a call over omnio_max_calls gets HTTP 429" do
    enable_realtime(max_calls: 1)
    attach_call_telemetry()
    _fake = start_fake_omnio()
    client = connect_client()

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000

    assert {:error, {:http_status, 429, _headers, body}} = RealtimeClient.connect()
    assert JSON.decode!(body)["error"]["type"] == "bridge_error"

    assert_receive {:telemetry_event, [:soniox_openai_bridge, :call, :rejected], %{count: 1},
                    %{}},
                   2_000
  end

  test "concurrent call admission respects the cap without overshoot or reject-all" do
    ensure_call_registry()
    cap = 3
    callers = 12
    parent = self()

    tasks =
      Enum.map(1..callers, fn _ ->
        Task.async(fn ->
          result = Admission.admit(cap)
          send(parent, {:admitted, self(), result})

          case result do
            {:ok, _call_id} ->
              receive do
                :release -> :ok
              end

            :at_capacity ->
              :ok
          end
        end)
      end)

    results =
      for _ <- 1..callers do
        assert_receive {:admitted, pid, result}, 2_000
        {pid, result}
      end

    accepted = for {pid, {:ok, _call_id}} <- results, do: pid
    rejected = for {_pid, :at_capacity} <- results, do: true

    assert length(accepted) == cap
    assert length(rejected) == callers - cap
    assert Registry.count(@call_registry) == cap

    Enum.each(accepted, &send(&1, :release))
    Task.await_many(tasks, 2_000)
  end

  @spec handle_telemetry([atom()], map(), map(), pid()) :: term()
  def handle_telemetry(event, measurements, metadata, pid) do
    send(pid, {:telemetry_event, event, measurements, metadata})
  end

  defp enable_realtime(opts \\ []) do
    config = Application.fetch_env!(@app, Config)

    config = %{
      config
      | omnio_api_key: Keyword.get(opts, :api_key, "test-omnio-key"),
        omnio_voice: Keyword.get(opts, :voice, config.omnio_voice),
        omnio_max_calls: Keyword.get(opts, :max_calls, config.omnio_max_calls)
    }

    Application.put_env(@app, Config, config)
    ensure_call_registry()
    config
  end

  defp ensure_call_registry do
    if Process.whereis(@call_registry) == nil do
      start_supervised!({Registry, keys: :unique, name: @call_registry})
    end
  end

  defp start_fake_omnio do
    fake = FakeOmnio.start(owner: self())
    on_exit(fn -> FakeOmnio.stop(fake) end)
    fake
  end

  defp connect_client(opts \\ []) do
    case RealtimeClient.connect(opts) do
      {:ok, client} ->
        on_exit(fn -> RealtimeClient.close(client) end)
        client

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp await_ready(client) do
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    session = %{
      "instructions" => "Hello",
      "tools" => [],
      "audio" => %{"output" => %{"voice" => "Emma"}}
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _create_json}, 2_000
    omnio
  end

  defp collect_error_events(client, acc) do
    receive do
      {:realtime_client, ^client, {:text, %{"type" => "error"} = error}} ->
        collect_error_events(client, [error | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  defp assert_single_error_and_close(client) do
    assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
    assert error["error"]["code"]
    assert_receive {:realtime_client, ^client, {:close, 1000, _reason}}, 2_000
    refute_receive {:realtime_client, ^client, {:text, _another}}, 200
  end

  defp attach_call_telemetry do
    id = {__MODULE__, make_ref()}

    events = [
      [:soniox_openai_bridge, :call, :active],
      [:soniox_openai_bridge, :call, :ended],
      [:soniox_openai_bridge, :call, :rejected]
    ]

    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_telemetry/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp attach_log_file do
    path =
      Path.join(
        System.tmp_dir!(),
        "soniox_realtime_log_#{System.unique_integer([:positive])}.log"
      )

    handler = :"soniox_realtime_test_handler_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :logger.remove_handler(handler)
      File.rm(path)
    end)

    :ok =
      :logger.add_handler(handler, :logger_std_h, %{
        level: :all,
        config: %{type: {:file, String.to_charlist(path)}},
        formatter: {LogFormatter, %{}}
      })

    path
  end

  defp parse_log(raw_log) do
    raw_log
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  defp catalog_http(conn) do
    payload =
      case conn.request_path do
        "/v1/tts-models" ->
          %{"models" => [%{"id" => "tts-rt-v2", "name" => "Realtime v2"}]}

        "/v1/voices" ->
          %{"voices" => []}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode!(payload))
  end

  defp restore_env(key, nil), do: Application.delete_env(@app, key)
  defp restore_env(key, value), do: Application.put_env(@app, key, value)
end
