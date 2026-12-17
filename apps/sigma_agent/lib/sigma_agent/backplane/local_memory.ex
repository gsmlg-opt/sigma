defmodule Sigma.Agent.Backplane.LocalMemory do
  @moduledoc """
  Host operations on Sigma's local memory store.

  Summary reads are bounded to 32,000 UTF-8 bytes and never create storage.
  Explicit resets remove all contents of the selected memory root while keeping
  its directory. Both operations use the same writer as the native memory tools.
  A reset waits for earlier writes, invalidates pagination cursors, and allows
  subsequent writes to create new notes. It does not change shared memory.
  """

  alias Sigma.Agent.Backplane.MemoryResources

  @spec summary(String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  defdelegate summary(root), to: MemoryResources

  @spec prompt_summary(String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  defdelegate prompt_summary(root), to: MemoryResources

  @doc "Clears the selected local memory store after an explicit user confirmation."
  @spec reset(String.t()) :: :ok | {:error, term()}
  defdelegate reset(root), to: MemoryResources
end
