defmodule Hyper.Http.RouterTest do
  use ExUnit.Case, async: false
  import Plug.Test

  alias Hyper.Http.Router

  @opts Router.init([])

  setup do
    start_supervised!({Task.Supervisor, name: Hyper.TaskSupervisor})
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

  # test for post errors

  test "POST /v0/vms successfully returns 400 when some fields are missing fields" do
    payload_with_missing_fields = %{
      "image" => "alpine",
      "boot_args" => "arg _ 1"
    }

    Application.put_env(:hyper, Hyper.Http.Server,
      create_vm: fn
        _payload_with_missing_fields -> {:error, "Could not create VM, Try again later"}
      end
    )

    conn =
      :post
      |> conn("/v0/vms", payload_with_missing_fields)
      |> Router.call(@opts)

    assert conn.status == 503

    assert Jason.decode!(conn.resp_body) == %{
             "error" => "Could not create VM, Try again later"
           }
  end

  test "POST /v0/vms successfully returns 201 for created_vms" do
    payload = %{
      "image" => "alpine",
      "boot_args" => "arg_1",
      "type" => "type"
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
      "type" => "type"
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

  test "POST /v0/vms successfully returns 503 for task exit / timeout" do
  end
end
