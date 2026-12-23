defmodule Hyper.Http.Server do
  @moduledoc """
   Server which contains logic which route handlers use
  """
  require Logger

  def ready do
    result =
      case Application.get_env(:hyper, __MODULE__, [])[:ready] do
        fun when is_function(fun, 0) -> fun.()
        _ -> Hyper.Http.Server.Health.ready()
      end

    case result do
      {:ok, _} -> :ok
      {:error, _} -> :error
    end
  end

  def list_vms(page_size, page_token \\ "") do
    case Application.get_env(:hyper, __MODULE__, [])[:list_vms] do
      fun when is_function(fun, 2) -> fun.(page_size, page_token)
      _ -> _list_vms(page_size, page_token)
    end
  end

  defp _list_vms(page_size, page_token) do
    case Hyper.Page.paginate(
           Hyper.Cluster.Routing.all(),
           page_size,
           page_token,
           Hyper.Pageable.Vm
         ) do
      {:ok, {page, next}} ->
        {:ok,
         Enum.map(
           page,
           fn {vm_id, _node} -> %{vm_id: vm_id} end
         ), next}

      {:error, bad_page_token} ->
        {:error, bad_page_token}
    end
  end

  def create_vm(payload) do
    case Application.get_env(:hyper, __MODULE__, [])[:create_vm] do
      fun when is_function(fun, 1) -> fun.(payload)
      _ -> _create_vm(payload)
    end
  end

  def _create_vm(payload) do
    %{
      "image" => image_ref,
      "boot_args" => boot_args,
      "instance_type" => type
    } = payload

    arch = Map.get(payload, "architecture", nil)
    label = Map.get(payload, "label")

    case Hyper.Img.OciLoader.load(image_ref, label) do
      {:ok, img_id} ->
        spec = %Hyper.Vm.Spec{
          img_id: img_id,
          type: type,
          arch: arch,
          boot_args: boot_args
        }

        with {:ok, pid} <- Hyper.create_vm(spec),
             vm_id when is_binary(vm_id) <- Hyper.id(pid),
             {:ok, ipv6} <- Hyper.address(pid) do
          {:created, vm_id, node(pid), ipv6}
        else
          nil -> {:error, :machine_unreachable}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def get_vm(id) do
    case Application.get_env(:hyper, __MODULE__, [])[:get_vm] do
      fun when is_function(fun, 1) ->
        fun.(id)

      _ ->
        case Hyper.whereis(id) do
          nil -> :not_found
          vm -> {:found, vm}
        end
    end
  end

  def get_vm_usage(id) do
    case Application.get_env(:hyper, __MODULE__, [])[:get_vm_usage] do
      fun when is_function(fun, 1) ->
        fun.(id)

      _ ->
        case Hyper.usage(id) do
          {:error, :not_found} -> :not_found
          {:ok, vm_usage} -> {:ok, vm_usage}
        end
    end
  end

  def fork_vm(vm_id) do
    case Application.get_env(:hyper, __MODULE__, [])[:fork_vm] do
      fun when is_function(fun, 1) ->
        fun.(vm_id)

      _ ->
        case Hyper.fork_vm(vm_id) do
          {:ok, vm} ->
            id = Hyper.id(vm)

            if id == nil do
              {:error, :machine_unreachable}
            else
              {:forked, id}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def stop_vm(vm_id) do
    case Application.get_env(:hyper, __MODULE__, [])[:stop_vm] do
      fun when is_function(fun, 1) ->
        fun.(vm_id)

      _ ->
        case Hyper.stop_vm(vm_id) do
          :ok -> :ok
          {:error, :not_found} -> {:error, :not_found}
          {:error, :unreachable} -> {:error, :unreachable}
        end
    end
  end

  def set_firewall(vm_id, get_firewall) do
    case Application.get_env(:hyper, __MODULE__, [])[:set_firewall] do
      fun when is_function(fun, 2) ->
        fun.(vm_id, get_firewall)

      _ ->
        _set_firewall(vm_id, get_firewall)
    end
  end

  def _set_firewall(vm_id, get_firewall) do
    firewall = %Hyper.Vm.Firewall{
      inbound: Map.get(get_firewall, "inbound"),
      outbound_blocked: Map.get(get_firewall, "outbound")
    }

    Hyper.set_vm_firewall(vm_id, firewall)
  rescue
    e ->
      Logger.error("Failed to set firewall: #{Exception.message(e)}")
      {:error, :runtime_error}
  end

  def exec_vm(id, argv, opts) do
    case Application.get_env(:hyper, __MODULE__, [])[:exec_vm] do
      fun when is_function(fun, 3) -> fun.(id, argv, opts)
      _ -> _exec_vm(id, argv, opts)
    end
  end

  def _exec_vm(id, argv, opts) do
    case Hyper.exec(id, argv, opts) do
      {:ok, %{stdout: stdout, stderr: stderr, exit_code: code}} ->
        if stderr in [nil, ""] do
          {:stdout, stdout, code}
        else
          {:stderr, stderr, code}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
