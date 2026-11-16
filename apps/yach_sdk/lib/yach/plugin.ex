defmodule Yach.Plugin do
  @moduledoc """
  The manifest a plugin declares to Yach.

  A plugin names its manifest module in its OTP application environment:

      def application do
        [mod: {MyPlugin.Application, []}, env: [yach_plugin: MyPlugin]]
      end

  `manifest/0` lists the modules implementing `Yach.Tool` and `Yach.Command`,
  the `Yach.Hook` and `Yach.Listener` callbacks with their ids and events, and
  skill and agent directories relative to the plugin source root. Hook and listener
  timeouts default to 5 000 ms. The manifest is static: Yach reads it
  once at install time and refuses a plugin whose manifest differs at boot.

  A plugin is trusted code: it runs on its own node for crash and dependency
  isolation, with the user's permissions and a connection to the host.

  See the [Writing Plugins](writing-plugins.md) guide for a complete example.
  """

  @type hook :: %{
          required(:id) => String.t(),
          required(:event) => String.t(),
          required(:module) => module(),
          optional(:timeout) => pos_integer()
        }

  @type listener :: %{
          required(:id) => String.t(),
          required(:event) => String.t(),
          required(:module) => module(),
          optional(:timeout) => pos_integer()
        }

  @type manifest :: %{
          optional(:tools) => [module()],
          optional(:commands) => [module()],
          optional(:hooks) => [hook()],
          optional(:listeners) => [listener()],
          optional(:skills) => [Path.t()],
          optional(:agents) => [Path.t()]
        }

  @callback manifest() :: manifest()
end
