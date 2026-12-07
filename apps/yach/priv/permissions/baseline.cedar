forbid (principal, action == Yach::Action::"call", resource)
when { context has path_error };

permit (principal, action == Yach::Action::"call", resource)
when { context.kind == "plugin" ||
       (context.kind == "builtin" && !(resource in [Yach::Tool::"bash", Yach::Tool::"edit", Yach::Tool::"write"])) };

permit (principal, action == Yach::Action::"call", resource)
when { resource in [Yach::Tool::"edit", Yach::Tool::"write"] && context has inside_project && context.inside_project };

permit (principal, action == Yach::Action::"call", resource)
when { context.kind == "mcp" && context has mcp_pass && context.mcp_pass };

permit (principal, action == Yach::Action::"call", resource)
when { context.kind == "a2a" && context has a2a_pass && context.a2a_pass };
