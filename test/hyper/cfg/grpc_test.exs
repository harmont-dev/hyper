defmodule Hyper.Cfg.GrpcTest do
  @moduledoc """
  Contracts on top of plain resolution: a `[grpc]` toml `cred` inline table
  (`{ cert = ..., key = ... }`) coerces into a `GRPC.Credential` while a
  pre-built credential passes through untouched; `server_options/1` omits
  `:cred` and `:adapter_opts` entirely at their plaintext defaults (a
  literal `cred: nil` reaching GRPC.Server.Supervisor is a different
  configuration than the key being absent) and carries them through when
  set.
  """
  use ExUnit.Case, async: false

  alias Hyper.Cfg.Grpc
  alias Hyper.Cfg.Toml

  @tls_port 50_072

  setup do
    Application.delete_env(:hyper, Grpc)
    Toml.put_cache(%{})

    on_exit(fn ->
      Application.delete_env(:hyper, Grpc)
      Toml.reload()
    end)

    :ok
  end

  test "a [grpc] toml table loads, with the cred inline table coerced to a GRPC.Credential" do
    Toml.put_cache(%{
      "grpc" => %{
        "enabled" => true,
        "port" => 50_061,
        "cred" => %{"cert" => "/etc/hyper/cert.pem", "key" => "/etc/hyper/key.pem"}
      }
    })

    config = Grpc.load()

    assert config.enabled == true
    assert config.port == 50_061
    assert %GRPC.Credential{ssl: ssl} = config.cred
    assert ssl[:certfile] == "/etc/hyper/cert.pem"
    assert ssl[:keyfile] == "/etc/hyper/key.pem"
  end

  test "a pre-built GRPC.Credential from config.exs passes through untouched" do
    cred = GRPC.Credential.new(ssl: [certfile: "/c.pem", keyfile: "/k.pem"])
    Application.put_env(:hyper, Grpc, cred: cred)

    assert Grpc.load().cred == cred
  end

  test "with no cred configured, load returns nil (plaintext)" do
    # The plaintext default: an absent cred must yield nil, never a defaulted
    # credential that would silently enable TLS.
    assert Grpc.load().cred == nil
  end

  test "server_options omits :cred and :adapter_opts at their plaintext defaults" do
    opts = Grpc.server_options(%Grpc{})

    assert opts[:endpoint] == Hyper.Grpc.Endpoint
    assert opts[:port] == 50_051
    refute Keyword.has_key?(opts, :cred)
    refute Keyword.has_key?(opts, :adapter_opts)
  end

  test "server_options keeps the adapter options when a credential is set" do
    cred = GRPC.Credential.new(ssl: [certfile: "/c.pem", keyfile: "/k.pem"])
    config = %Grpc{port: 50_061, cred: cred, adapter_opts: [ip: {0, 0, 0, 0}]}

    opts = Grpc.server_options(config)

    assert opts[:port] == 50_061
    assert opts[:adapter_opts][:ip] == {0, 0, 0, 0}
  end

  @tag :tmp_dir
  test "a [grpc] toml cred serves TLS with that certificate", %{tmp_dir: tmp_dir} do
    {:ok, _} = Application.ensure_all_started(:grpc_server)
    signed = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: signed, intermediates: [], peer: signed}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    {key_type, key_der} = server[:key]
    cert = write_pem(tmp_dir, "cert.pem", {:Certificate, server[:cert], :not_encrypted})
    key = write_pem(tmp_dir, "key.pem", {key_type, key_der, :not_encrypted})

    Toml.put_cache(%{
      "grpc" => %{"port" => @tls_port, "cred" => %{"cert" => cert, "key" => key}}
    })

    start_supervised!({GRPC.Server.Supervisor, Grpc.server_options(Grpc.load())})

    assert {:ok, socket} =
             :ssl.connect(~c"127.0.0.1", @tls_port,
               verify: :verify_peer,
               cacerts: client[:cacerts],
               server_name_indication: :disable,
               alpn_advertised_protocols: ["h2"]
             )

    assert :ssl.peercert(socket) == {:ok, server[:cert]}
    assert :ssl.negotiated_protocol(socket) == {:ok, "h2"}
    :ok = :ssl.close(socket)
  end

  defp write_pem(dir, name, entry) do
    path = Path.join(dir, name)
    File.write!(path, :public_key.pem_encode([entry]))
    path
  end
end
