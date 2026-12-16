defmodule Hyper.Http.RouterTest do
  use ExUnit.Case, async: false
  import Plug.Test

  alias Hyper.Http.Router

  @opts Router.init([])

  setup do
    previous = Application.get_env(:hyper, Hyper.Http.Server)
    on_exit(fn -> Application.put_env(:hyper, Hyper.Http.Server, previous) end)
    :ok
  end

  test "Hyper System is live" do
    conn =
      :get
      |> conn("/healthz")
      |> Router.call(@opts)

    assert conn.state == :sent
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body) == %{"status" => "Hyper System is live"}
  end

  test "Hyper System is ready: database and cluster are up" do
    Application.put_env(:hyper, Hyper.Http.Server,
      ready: fn -> {:ok, %{"database" => "up", "cluster" => "up"}} end
    )

    conn =
      :get
      |> conn("/readyz")
      |> Router.call(@opts)

    assert conn.status == 200

    assert Jason.decode!(conn.resp_body) == %{
             "status" => "Hyper System DB and Cluster are ready"
           }
  end

  test "Hyper System is not ready: database is down and cluster is up" do
    Application.put_env(:hyper, Hyper.Http.Server,
      ready: fn -> {:error, %{"database" => "down", "cluster" => "up"}} end
    )

    conn =
      :get
      |> conn("/readyz")
      |> Router.call(@opts)

    assert conn.status == 503

    assert Jason.decode!(conn.resp_body) == %{
             "status" => "Hyper System DB and Cluster not ready, Please try again later"
           }
  end

  test "Hyper System is not ready: database is up and cluster is down" do
    Application.put_env(:hyper, Hyper.Http.Server,
      ready: fn -> {:error, %{"database" => "up", "cluster" => "down"}} end
    )

    conn =
      :get
      |> conn("/readyz")
      |> Router.call(@opts)

    assert conn.status == 503

    assert Jason.decode!(conn.resp_body) == %{
             "status" => "Hyper System DB and Cluster not ready, Please try again later"
           }
  end

  test "unknown endpoint returns 404" do
    conn =
      :get
      |> conn("/missing", "")
      |> Router.call(@opts)

    assert conn.state == :sent
    assert conn.status == 404
  end

  test "GET /v0/vms list_vms endpoint successfully returns the results as JSON" do
    Application.put_env(:hyper, Hyper.Http.Server,
      list_vms: fn
        2, "tok" -> {:ok, [%{vm_id: "vm-1"}], "next"}
        _, _ -> {:ok, [], ""}
      end
    )

    conn =
      :get
      |> conn("/v0/vms", %{page_size: 2, page_token: "tok"})
      |> Router.call(@opts)

    assert conn.status == 200

    assert Jason.decode!(conn.resp_body) == %{
             "vms" => [%{"vm_id" => "vm-1"}],
             "next_page_token" => "next"
           }
  end

  test "GET /v0/vms list_vms endpoint with bad_token successfully returns 400" do
    Application.put_env(:hyper, Hyper.Http.Server,
      list_vms: fn
        2, "bogus_token" -> {:error, "29bee526-4d8d-4230-b3c9-c8e9f2c64896"}
        _, _ -> {:ok, [], ""}
      end
    )

    conn =
      :get
      |> conn("/v0/vms", %{page_size: 2, page_token: "bogus_token"})
      |> Router.call(@opts)

    assert conn.status == 400

    assert Jason.decode!(conn.resp_body) == %{
             "error" => "Could not fetch VMs. Bad page token 29bee526-4d8d-4230-b3c9-c8e9f2c64896"
           }
  end

  test "GET /v0/vms/:id returns 200 successfully with correct id" do
    Application.put_env(:hyper, Hyper.Http.Server,
      get_vm: fn
        "vm-on-node-1" -> {:found, %{"vm_id" => "vm-on-node-1"}}
        _ -> :not_found
      end
    )

    conn =
      :get
      |> conn("/v0/vms/vm-on-node-1")
      |> Router.call(@opts)

    assert conn.status == 200

    assert Jason.decode!(conn.resp_body) == %{
             "status" => "Found",
             "vm" => %{"vm_id" => "vm-on-node-1"}
           }
  end

  test "POST /v0/vms successfully returns 400 when some fields are missing fields" do
    payload_with_missing_fields = %{
      "image" => "alpine",
      "boot_args" => "arg_1"
    }

    conn =
      :post
      |> conn("/v0/vms", payload_with_missing_fields)

    assert_raise Hyper.Http.Plugs.VerifyRequest.IncompleteRequestError, fn ->
      Router.call(conn, @opts)
    end

    assert {400, _headers, body} = sent_resp(conn)
    assert body == "missing required field(s): instance_type"
  end

  test "POST /v0/vms successfully returns 201 for created_vms" do
    payload = %{
      "image" => "alpine",
      "boot_args" => "arg_1",
      "instance_type" => ":micro"
    }

    Application.put_env(:hyper, Hyper.Http.Server,
      create_vm: fn
        _payload -> {:created, 23, "node-id", "2041:0:140F::875B:131B"}
      end
    )

    conn =
      :post
      |> conn("/v0/vms", payload)
      |> Router.call(@opts)

    assert conn.status == 201

    assert Jason.decode!(conn.resp_body) == %{
             "status" => "created",
             "vm_id" => 23,
             "ip_address" => "2041:0:140F::875B:131B"
           }
  end

  test "POST /v0/vms successfully returns 503 for machine_unreachable" do
    payload = %{
      "image" => "alpine",
      "boot_args" => "arg_1",
      "instance_type" => ":micro"
    }

    Application.put_env(:hyper, Hyper.Http.Server,
      create_vm: fn
        _payload -> {:error, :machine_unreachable}
      end
    )

    conn =
      :post
      |> conn("/v0/vms", payload)
      |> Router.call(@opts)

    assert conn.status == 503

    assert Jason.decode!(conn.resp_body) == %{"status" => "Machine Unreachable"}
  end

  test "POST /v0/vms/:id/fork successfully returns 503 forked when service crashes" do
    Application.put_env(:hyper, Hyper.Http.Server,
      fork_vm: fn
        "invalid-node-1" -> {:error, "machine crashed"}
        _ -> {:error, "machine crashed"}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/invalid-node-1/fork")
      |> Router.call(@opts)

    assert conn.status == 503
  end

  test "POST /v0/vms/:id/fork successfully returns 503 when is nil" do
    Application.put_env(:hyper, Hyper.Http.Server,
      fork_vm: fn
        nil -> {:error, :machine_unreachable}
        _ -> {:error, "machine crashed"}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/invalid-node-1/fork")
      |> Router.call(@opts)

    assert conn.status == 503
  end

  test "POST /v0/vms/:id/fork successfully returns 204 with valid vm_id" do
    id = "vm-on-node-2"

    Application.put_env(:hyper, Hyper.Http.Server,
      fork_vm: fn
        "vm-on-node-1" -> {:forked, id}
        _ -> {:error, "not_found"}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/vm-on-node-1/fork")
      |> Router.call(@opts)

    assert conn.status == 200

    assert Jason.decode(conn.resp_body) ==
             {:ok,
              %{
                "status" => "Forked",
                "vm" => id
              }}
  end

  test "POST /v0/vms/:id/stop successfully returns 200 with valid vm_id" do
    Application.put_env(:hyper, Hyper.Http.Server,
      stop_vm: fn
        "vm-on-node-1" -> :ok
        _ -> {:error, :not_found}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/vm-on-node-1/stop")
      |> Router.call(@opts)

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body) == %{"status" => "Machine stopped"}
  end

  test "POST /v0/vms/:id/stop successfully returns 503 with valid vm_id" do
    Application.put_env(:hyper, Hyper.Http.Server,
      stop_vm: fn
        "vm-on-node-1" -> {:error, :unreachable}
        _ -> {:error, :not_found}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/vm-on-node-1/stop")
      |> Router.call(@opts)

    assert conn.status == 404
    assert Jason.decode!(conn.resp_body) == %{"status" => "Machine unreachable"}
  end

  test "POST /v0/vms/:id/stop successfully returns 404 with valid vm_id" do
    Application.put_env(:hyper, Hyper.Http.Server,
      stop_vm: fn
        "vm-on-node-1" -> {:error, :not_found}
        _ -> {:error, :unreachable}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/vm-on-node-1/stop")
      |> Router.call(@opts)

    assert conn.status == 404
    assert Jason.decode!(conn.resp_body) == %{"status" => "Machine with vm-on-node-1 not found"}
  end

  test "GET /v0/vms/:id/usage successfully returns 404 for usage when vm id is invalid" do
    Application.put_env(:hyper, Hyper.Http.Server,
      get_vm_usage: fn
        "invalid-node-1" -> :not_found
      end
    )

    conn =
      :get
      |> conn("/v0/vms/invalid-node-1/usage")
      |> Router.call(@opts)

    assert conn.status == 404

    assert Jason.decode!(conn.resp_body) == %{"status" => "Machine with invalid-node-1 not found"}
  end

  test "GET /v0/vms/:id/usage successfully returns 200 for usage when node id is valid" do
    Application.put_env(:hyper, Hyper.Http.Server,
      get_vm_usage: fn
        "vm-on-node-1" -> {:ok, 10_023}
      end
    )

    conn =
      :get
      |> conn("/v0/vms/vm-on-node-1/usage")
      |> Router.call(@opts)

    assert conn.status == 200

    assert Jason.decode!(conn.resp_body) == %{"vm_usage" => 10_023}
  end

  test "PUT /v0/vms/:vm_id/set_firewall returns 200 " do
    firewall = %{
      "inbound" => [%{"protocol" => "tcp", "ports" => [22, 22]}],
      "outbound" => false
    }

    Application.put_env(:hyper, Hyper.Http.Server,
      set_firewall: fn
        "vm-on-node-1", ^firewall -> :ok
        _, _ -> {:error, :runtime_error}
      end
    )

    conn =
      :put
      |> conn("/v0/vms/vm-on-node-1/set_firewall", %{"firewall" => firewall})
      |> Router.call(@opts)

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body) == %{"status" => "Firewall set"}
  end

  test "PUT /v0/vms/:vm_id/set_firewall returns 404" do
    firewall = %{
      "inbound" => [%{"protocol" => "tcp", "ports" => [22, 22]}],
      "outbound" => false
    }

    Application.put_env(:hyper, Hyper.Http.Server,
      set_firewall: fn
        "vm-on-node-1", ^firewall -> {:error, :not_found}
        _, _ -> {:error, :runtime_error}
      end
    )

    conn =
      :put
      |> conn("/v0/vms/vm-on-node-1/set_firewall", %{"firewall" => firewall})
      |> Router.call(@opts)

    assert conn.status == 404
    assert Jason.decode!(conn.resp_body) == %{"status" => "Machine with vm-on-node-1 not found"}
  end

  test "PUT /v0/vms/:vm_id/set_firewall returns 503" do
    firewall = %{
      "inbound" => [%{"protocol" => "tcp", "ports" => [22, 22]}],
      "outbound" => false
    }

    Application.put_env(:hyper, Hyper.Http.Server,
      set_firewall: fn
        "vm-on-node-1", ^firewall -> {:error, :machine_unreachable}
        _, _ -> {:error, :runtime_error}
      end
    )

    conn =
      :put
      |> conn("/v0/vms/vm-on-node-1/set_firewall", %{"firewall" => firewall})
      |> Router.call(@opts)

    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"status" => "Machine Unreachable"}
  end

  test "PUT /v0/vms/:vm_id/set_firewall returns 500" do
    firewall = %{
      "inbound" => [%{"protocol" => "tcp", "ports" => [22, 22]}],
      "outbound" => false
    }

    Application.put_env(:hyper, Hyper.Http.Server,
      set_firewall: fn
        "vm-on-node-1", ^firewall -> {:error, "service unavailable"}
        _, _ -> {:error, :runtime_error}
      end
    )

    conn =
      :put
      |> conn("/v0/vms/vm-on-node-1/set_firewall", %{"firewall" => firewall})
      |> Router.call(@opts)

    assert conn.status == 500

    assert Jason.decode!(conn.resp_body) == %{
             "status" => "Could not set firewall, try again later"
           }
  end

  test "POST /v0/vms/:id/exec returns 200 with stdout" do
    Application.put_env(:hyper, Hyper.Http.Server,
      exec_vm: fn vm_id, argv, opts ->
        assert vm_id == "vm-on-node-1"
        assert argv == ["echo", "hello"]
        assert opts == %{}
        {:stdout, "hello\n", 0}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/vm-on-node-1/exec", %{"argv" => ["echo", "hello"], "opts" => %{}})
      |> Router.call(@opts)

    assert conn.status == 200

    assert Jason.decode!(conn.resp_body) == %{
             "status" => "stdout",
             "output" => "hello\n",
             "exit_code" => 0
           }
  end

  test "POST /v0/vms/:id/exec returns 200 with stderr" do
    Application.put_env(:hyper, Hyper.Http.Server,
      exec_vm: fn "vm-on-node-1", ["ls", "/nope"], %{} ->
        {:stderr, "not found\n", 1}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/vm-on-node-1/exec", %{"argv" => ["ls", "/nope"], "opts" => %{}})
      |> Router.call(@opts)

    assert conn.status == 200

    assert Jason.decode!(conn.resp_body) == %{
             "status" => "stderr",
             "output" => "not found\n",
             "exit_code" => 1
           }
  end

  test "POST /v0/vms/:id/exec returns 503 on error" do
    Application.put_env(:hyper, Hyper.Http.Server,
      exec_vm: fn "vm-on-node-1", _argv, _opts ->
        {:error, :node_unreachable}
      end
    )

    conn =
      :post
      |> conn("/v0/vms/vm-on-node-1/exec", %{"argv" => ["echo", "hello"], "opts" => %{}})
      |> Router.call(@opts)

    assert conn.status == 503

    assert Jason.decode!(conn.resp_body) == %{
             "status" =>
               "Could not execute request on Machine with vm-on-node-1, Please try again later"
           }
  end
end
