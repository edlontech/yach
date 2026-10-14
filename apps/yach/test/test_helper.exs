Mimic.copy(File)
Mimic.copy(Sycophant)
Mimic.copy(Yach.Tools.Read)
Mimic.copy(Yach.Plugins)
Mimic.copy(Yach.MCP.Catalog)
Mimic.copy(Yach.UI)
Mimic.copy(Yach.Plugin.Call)

home = Application.fetch_env!(:yach, :plugins_home)
File.mkdir_p!(Path.join(home, ".yach"))
File.write!(Path.join(home, ".yach/plugins.exs"), "%{plugins: [], safety: false}")

ExUnit.start(exclude: [:integration])
Ecto.Adapters.SQL.Sandbox.mode(Yach.Repo, :manual)
