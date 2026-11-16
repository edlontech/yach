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

  `settings` are values the user can change from `/plugins` and `/settings`.
  Each has a `key` of lowercase letters, digits and underscores, a `type`, a
  `doc` line and an optional `default`, written the way a user would type it
  (a duration is `"5m"`). A `:secret` is kept in the OS keychain and has no
  default. Callbacks read the current values from `context.settings`, a map
  keyed by `key`; an unset setting without a default is `nil`.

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

  @type setting_type ::
          :boolean
          | :pos_integer
          | :non_neg_integer
          | :fraction
          | :duration
          | :duration_or_zero
          | :model
          | :string
          | :secret
          | {:enum, [String.t()]}

  @type setting :: %{
          required(:key) => String.t(),
          required(:type) => setting_type(),
          required(:doc) => String.t(),
          optional(:default) => String.t() | number() | boolean() | nil
        }

  @type manifest :: %{
          optional(:tools) => [module()],
          optional(:commands) => [module()],
          optional(:hooks) => [hook()],
          optional(:listeners) => [listener()],
          optional(:skills) => [Path.t()],
          optional(:agents) => [Path.t()],
          optional(:settings) => [setting()]
        }

  @callback manifest() :: manifest()
end
