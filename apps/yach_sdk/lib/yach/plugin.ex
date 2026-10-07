defmodule Yach.Plugin do
  @moduledoc """
  The manifest a plugin declares to Yach.

  A plugin names its manifest module in its OTP application environment:

      def application do
        [mod: {MyPlugin.Application, []}, env: [yach_plugin: MyPlugin]]
      end

  `manifest/0` lists the modules implementing `Yach.Tool` and `Yach.Command`,
  the `Yach.Hook` callbacks with their ids and events, and skill directories
  relative to the plugin source root. The manifest is static: Yach reads it
  once at install time and refuses a plugin whose manifest differs at boot.
  """

  @type hook :: %{
          required(:id) => String.t(),
          required(:event) => String.t(),
          required(:module) => module(),
          optional(:timeout) => pos_integer()
        }

  @type manifest :: %{
          optional(:tools) => [module()],
          optional(:commands) => [module()],
          optional(:hooks) => [hook()],
          optional(:skills) => [Path.t()]
        }

  @callback manifest() :: manifest()
end
