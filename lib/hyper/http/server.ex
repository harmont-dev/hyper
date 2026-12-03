defmodule Hyper.Http.Server do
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
      "type" => type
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

  def set_firewall(vm_id, get_firewall) do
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
end
