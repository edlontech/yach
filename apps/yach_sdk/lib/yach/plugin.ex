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

  `panels` are status boards the plugin brings, each a structure as the
  `panel` tool defines one (`name`, `title`, optional `instruction` and 1 to
  12 typed `fields`) plus `writers`: `:plugin` (the default), `:model` or
  `:both`, saying who may set its values. A session names them
  `<plugin id>/<name>`. The plugin shows and updates them with
  `Yach.UI.panel/3`; the model and the user can activate them like any other
  structure.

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

  @type panel_field :: %{
          required(:name) => String.t(),
          required(:type) =>
            :text
            | :number
            | :status
            | :progress
            | :list
            | :gauge
            | :sparkline
            | :bar_chart
            | :table,
          optional(:label) => String.t(),
          optional(:unit) => String.t(),
          optional(:columns) => [String.t()]
        }

  @type panel :: %{
          required(:name) => String.t(),
          required(:title) => String.t(),
          required(:fields) => [panel_field()],
          optional(:instruction) => String.t(),
          optional(:writers) => :plugin | :model | :both
        }

  @type manifest :: %{
          optional(:tools) => [module()],
          optional(:commands) => [module()],
          optional(:hooks) => [hook()],
          optional(:listeners) => [listener()],
          optional(:skills) => [Path.t()],
          optional(:agents) => [Path.t()],
          optional(:settings) => [setting()],
          optional(:panels) => [panel()]
        }

  @callback manifest() :: manifest()
end
