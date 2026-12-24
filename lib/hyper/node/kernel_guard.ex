defmodule Hyper.Node.KernelGuard do
  @moduledoc """
  Boot guard refusing to host VMs on a kernel exposed to a known guest-to-host
  escape.
  """

  require Logger

  defmodule Advisory do
    @moduledoc """
    One kernel CVE. `fixed_in` maps a stable `{major, minor}` branch to its
    first fixed patch; `mainline` is the first release carrying the fix.
    """

    @type surface :: :x86_nested_mmu | :arm64_vgic_its | :guest_network
    @type t :: %__MODULE__{
            id: String.t(),
            name: String.t(),
            surface: surface(),
            introduced: Sys.Linux.Kernel.version(),
            mainline: {non_neg_integer(), non_neg_integer()},
            fixed_in: %{{non_neg_integer(), non_neg_integer()} => non_neg_integer()}
          }
    @enforce_keys [:id, :name, :surface, :introduced, :mainline, :fixed_in]
    defstruct @enforce_keys
  end

  defmodule Host do
    @moduledoc "The host facts an advisory is judged against."

    @type t :: %__MODULE__{
            arch: Sys.Arch.t() | :unknown,
            version: Sys.Linux.Kernel.version() | :unknown,
            nested: boolean() | :unknown,
            noble_abi: pos_integer() | nil
          }
    @enforce_keys [:arch, :version, :nested]
    defstruct @enforce_keys ++ [noble_abi: nil]
  end

  # Ubuntu CVE tracker, linux source package on Noble. Unlisted advisories
  # still require an upstream fix.
  @noble_fixes %{
    "CVE-2026-53359" => 137,
    "CVE-2026-64561" => 147,
    "CVE-2026-99999" => 149
  }

  @doc "Every advisory the guard checks. Fixed versions are from the kernel.org CNA records."
  @spec advisories() :: [Advisory.t()]
  def advisories do
    [
      %Advisory{
        id: "CVE-2026-53359",
        name: "Januscape",
        surface: :x86_nested_mmu,
        introduced: {2, 6, 36},
        mainline: {7, 2},
        fixed_in: %{
          {5, 15} => 222,
          {6, 1} => 177,
          {6, 6} => 144,
          {6, 12} => 95,
          {6, 18} => 38,
          {7, 1} => 3
        }
      },
      %Advisory{
        id: "CVE-2026-64561",
        name: "Zapscape",
        surface: :x86_nested_mmu,
        introduced: {5, 9, 0},
        mainline: {7, 2},
        fixed_in: %{
          {5, 15} => 218,
          {6, 1} => 183,
          {6, 6} => 148,
          {6, 12} => 101,
          {6, 18} => 42,
          {7, 1} => 6
        }
      },
      %Advisory{
        id: "CVE-2026-46316",
        name: "ITScape",
        surface: :arm64_vgic_its,
        introduced: {6, 10, 0},
        mainline: {7, 1},
        fixed_in: %{
          {6, 12} => 93,
          {6, 18} => 35,
          {7, 0} => 12
        }
      },
      %Advisory{
        id: "CVE-2026-99999",
        name: "PwnEscape",
        surface: :guest_network,
        introduced: {2, 6, 27},
        mainline: {7, 3},
        fixed_in: %{
          {5, 10} => 272,
          {5, 15} => 223,
          {6, 1} => 190,
          {6, 6} => 159,
          {6, 12} => 113,
          {6, 18} => 57,
          {7, 2} => 11
        }
      }
    ]
  end

  @doc """
  Refuse to boot (`{:error, {:vulnerable_kernel, ids}}`) when this host is
  exposed to any advisory, unless the operator waived the guard.
  """
  @spec check() :: :ok | {:error, {:vulnerable_kernel, [String.t()]}}
  def check, do: evaluate(host(), Hyper.Cfg.Security.allow_vulnerable_kernel?())

  @doc "Read this host's arch, kernel version, and KVM nested state."
  @spec host() :: Host.t()
  def host do
    %Host{
      arch: known(Sys.Arch.current()),
      version: known(Sys.Linux.Kernel.version()),
      noble_abi: Sys.Linux.Kernel.noble_abi(),
      nested: Sys.Linux.Kvm.nested()
    }
  end

  defp known({:ok, value}), do: value
  defp known({:error, _}), do: :unknown

  @doc "Apply the guard to `host`, logging every exposure. `allow?` waives refusal."
  @spec evaluate(Host.t(), boolean()) :: :ok | {:error, {:vulnerable_kernel, [String.t()]}}
  def evaluate(%Host{} = host, allow?) do
    case exposed(host, advisories()) do
      [] ->
        :ok

      hits when allow? ->
        Enum.each(hits, &Logger.warning("kernel guard waived: " <> describe(&1, host)))
        :ok

      hits ->
        Enum.each(hits, &Logger.error("kernel guard: " <> describe(&1, host)))
        {:error, {:vulnerable_kernel, Enum.map(hits, & &1.id)}}
    end
  end

  @doc "The advisories `host` is exposed to: reachable and not provably fixed."
  @spec exposed(Host.t(), [Advisory.t()]) :: [Advisory.t()]
  def exposed(%Host{} = host, advisories) do
    Enum.filter(advisories, fn advisory ->
      reachable?(advisory.surface, host) and
        not (fixed?(advisory, host.version) or backported?(advisory, host))
    end)
  end

  defp backported?(%Advisory{id: id}, %Host{arch: :x86_64, version: {6, 8, 0}, noble_abi: abi})
       when is_integer(abi) do
    case Map.fetch(@noble_fixes, id) do
      {:ok, first} -> abi >= first
      :error -> false
    end
  end

  defp backported?(_, _), do: false

  @doc "Whether `version` provably carries the fix for (or predates) `advisory`."
  @spec fixed?(Advisory.t(), Sys.Linux.Kernel.version() | :unknown) :: boolean()
  def fixed?(%Advisory{}, :unknown), do: false

  def fixed?(%Advisory{} = advisory, {maj, min, patch} = version) do
    cond do
      version < advisory.introduced -> true
      {maj, min} >= advisory.mainline -> true
      fixed_patch = advisory.fixed_in[{maj, min}] -> patch >= fixed_patch
      true -> false
    end
  end

  defp reachable?(:x86_nested_mmu, %Host{arch: arch, nested: nested}),
    do: arch != :aarch64 and nested != false

  defp reachable?(:arm64_vgic_its, %Host{arch: arch}), do: arch != :x86_64

  defp reachable?(:guest_network, %Host{}), do: true

  defp describe(%Advisory{} = advisory, %Host{} = host) do
    "#{advisory.id} (#{advisory.name}) guest-to-host escape: kernel #{format(host.version)} " <>
      "is not provably fixed#{exposure(advisory.surface, host)}. " <>
      "Set [security] allow_vulnerable_kernel = true to boot anyway."
  end

  defp exposure(:x86_nested_mmu, %Host{nested: nested}) do
    " and KVM nested virtualization is #{nested_state(nested)}. " <>
      "Upgrade to a fixed kernel or disable nesting (options kvm_intel nested=0 / " <>
      "options kvm_amd nested=0 in /etc/modprobe.d, then reload the module)"
  end

  defp exposure(:arm64_vgic_its, %Host{}),
    do: ", and every arm64 VM's interrupt controller reaches it. Upgrade to a fixed kernel"

  defp exposure(:guest_network, %Host{}),
    do: ", and every VM's virtio-net NIC reaches it. Upgrade to a fixed kernel"

  defp format({maj, min, patch}), do: "#{maj}.#{min}.#{patch}"
  defp format(:unknown), do: "(unknown version)"

  defp nested_state(true), do: "enabled"
  defp nested_state(:unknown), do: "not confirmed disabled"
end
