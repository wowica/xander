Logger.configure(level: :error)

# Configure ExUnit to exclude integration tests by default
ExUnit.configure(exclude: [:integration])

ExUnit.start()

defmodule Xander.TestSocket do
  # The path of a Unix socket has at most 103 bytes on macOS and 107 on Linux, so a
  # long TMPDIR can't be used.
  @max_size 103

  @doc """
  Returns the path of a Unix socket with the given name.
  """
  def path(name) do
    path = Path.join(System.tmp_dir!(), name)
    if byte_size(path) <= @max_size, do: path, else: Path.join("/tmp", name)
  end
end
