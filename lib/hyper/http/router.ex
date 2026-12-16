defmodule Hyper.Http.Router do
  @moduledoc """
  Public HTTP interface for Hyper VMs.

    * `GET /healthz` - liveness probe; no dependency checks.
    * `GET /readyz` - readiness probe for the database and cluster.
    * `GET /v0/vms` - list VMs using `page_size` and `page_token`; responds with
      `vms` and `next_page_token`.
    * `POST /v0/vms` - create a VM from `image`, `boot_args`, and `type`, with
      optional `architecture` and `label`.
    * `GET /v0/vms/:id` - get one VM.
    * `POST /v0/vms/:vm_id/fork` - fork a VM.
    * `POST /v0/vms/:vm_id/stop` - stop a VM.
    * `PUT /v0/vms/:vm_id/set_firewall` - set a VM firewall.
    * `GET /v0/vms/:id/usage` - metered usage for a VM.
    * `POST /v0/vms/:id/exec` - execute a command in the guest.
  """

  use Plug.Router
  use Plug.ErrorHandler

  require Logger
  alias Hyper.Http.Plugs.VerifyRequest

  plug(:match)

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason
  )

  plug(VerifyRequest,
    required_fields: %{
      {"POST", "/v0/vms"} => ["image", "instance_type", "boot_args"]
    }
  )

  plug(:dispatch)

  get "/healthz" do
    send_json_response(conn, 200, %{status: "Hyper System is live"})
  end

  get "/readyz" do
    case Hyper.Http.Server.ready() do
      :ok ->
        send_json_response(conn, 200, %{status: "Hyper System DB and Cluster are ready"})

      :error ->
        send_json_response(conn, 503, %{
          status: "Hyper System DB and Cluster not ready, Please try again later"
        })
    end
  end

  get "/v0/vms" do
    params = conn.query_params

    page_size =
      case Map.get(params, "page_size", "10") |> Integer.parse() do
        {size, ""} -> size
        _ -> 0
      end

    page_token = Map.get(params, "page_token", "")

    case Hyper.Http.Server.list_vms(page_size, page_token) do
      {:ok, vm_ids, next_token} ->
        send_json_response(conn, 200, %{vms: vm_ids, next_page_token: next_token})

      {:error, bad_page_token} ->
        send_json_response(conn, 400, %{
          error: "Could not fetch VMs. Bad page token #{bad_page_token}"
        })
    end
  end

  post "/v0/vms" do
    %Plug.Conn{body_params: payload} = conn

    case Hyper.Http.Server.create_vm(payload) do
      {:created, vm_id, _node_id, ipv6} ->
        send_json_response(conn, 201, %{
          status: "created",
          vm_id: vm_id,
          ip_address: ipv6
        })

      {:error, :machine_unreachable} ->
        send_json_response(conn, 503, %{status: "Machine Unreachable"})

      {:error, _reason} ->
        send_json_response(conn, 500, %{error: "Could not create VM, Try again later"})
    end
  end

  get "/v0/vms/:id" do
    case Hyper.Http.Server.get_vm(id) do
      :not_found -> send_json_response(conn, 404, %{status: "Not Found"})
      {:found, vm} -> send_json_response(conn, 200, %{status: "Found", vm: vm})
    end
  end

  post "/v0/vms/:vm_id/fork" do
    case Hyper.Http.Server.fork_vm(vm_id) do
      {:forked, vm} ->
        send_json_response(conn, 200, %{status: "Forked", vm: vm})

      {:error, :machine_unreachable} ->
        send_json_response(conn, 503, %{status: "Machine Unreachable"})

      {:error, _} ->
        send_json_response(conn, 503, %{status: "Could not fork vm, try again later"})
    end
  end

  post "/v0/vms/:vm_id/stop" do
    case Hyper.Http.Server.stop_vm(vm_id) do
      :ok ->
        send_json_response(conn, 200, %{status: "Machine stopped"})

      {:error, :not_found} ->
        send_json_response(conn, 404, %{status: "Machine with #{vm_id} not found"})

      {:error, :unreachable} ->
        send_json_response(conn, 404, %{status: "Machine unreachable"})
    end
  end

  put "/v0/vms/:vm_id/set_firewall" do
    get_firewall = Map.get(conn.body_params, "firewall")

    case Hyper.Http.Server.set_firewall(vm_id, get_firewall) do
      :ok ->
        send_json_response(conn, 200, %{status: "Firewall set"})

      {:error, :not_found} ->
        send_json_response(conn, 404, %{status: "Machine with #{vm_id} not found"})

      {:error, :machine_unreachable} ->
        send_json_response(conn, 503, %{status: "Machine Unreachable"})

      {:error, _} ->
        send_json_response(conn, 500, %{status: "Could not set firewall, try again later"})
    end
  end

  get "/v0/vms/:id/usage" do
    case Hyper.Http.Server.get_vm_usage(id) do
      :not_found ->
        send_json_response(conn, 404, %{status: "Machine with #{id} not found"})

      {:ok, vm_usage} ->
        send_json_response(conn, 200, %{vm_usage: vm_usage})
    end
  end

  post "/v0/vms/:id/exec" do
    get_argv = Map.get(conn.body_params, "argv")
    get_opts = Map.get(conn.body_params, "opts")

    case Hyper.Http.Server.exec_vm(id, get_argv, get_opts) do
      {:stderr, stderr, code} ->
        send_json_response(conn, 200, %{
          status: "stderr",
          output: stderr,
          exit_code: code
        })

      {:stdout, stdout, code} ->
        send_json_response(conn, 200, %{
          status: "stdout",
          output: stdout,
          exit_code: code
        })

      {:error, _} ->
        send_json_response(conn, 503, %{
          status: "Could not execute request on Machine with #{id}, Please try again later"
        })
    end
  end

  match _ do
    send_json_response(conn, 404, "Oops! Endpoint not found")
  end

  defp send_json_response(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "store")
    |> send_resp(status, Jason.encode!(body))
  end

  @impl Plug.ErrorHandler
  def handle_errors(%Plug.Conn{state: :sent} = conn, _meta), do: conn

  def handle_errors(
        conn,
        %{
          kind: :error,
          reason:
            %VerifyRequest.IncompleteRequestError{
              message: msg
            } = _reason
        }
      ) do
    send_resp(conn, conn.status, msg)
  end

  def handle_errors(conn, %{kind: :error, reason: %Plug.Parsers.ParseError{} = error}) do
    send_resp(conn, 400, Exception.message(error))
  end

  def handle_errors(conn, %{kind: :error, reason: %Plug.Conn.InvalidQueryError{} = error}) do
    send_resp(conn, 400, Exception.message(error))
  end

  def handle_errors(conn, %{kind: kind, reason: reason, stack: stack}) do
    Logger.error(Exception.format(kind, reason, stack))
    send_resp(conn, 500, "internal server error")
  end
end
