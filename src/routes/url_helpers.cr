# Named route helpers (`*_path` / `*_url`) — the Rails url_helpers
# analogue. Routes are drawn at RUNTIME (`config/routes.cr` runs as
# plain code after the controllers are compiled), so a compile-time
# table is not an option; instead each call to a missing `*_path`/
# `*_url` method expands — via `macro method_missing`, the pattern
# already used by action_view_cr's TagBuilder — into a method that
# resolves the name against the route set at runtime and builds the
# path. `method_missing` only fires when no explicit method exists:
# hand-written helpers in the app keep shadowing generated ones.
#
# Semantics (minimal Rails parity, see README "Named route helpers"):
# - positional args fill dynamic segments left-to-right; objects
#   responding to `to_param` are converted (room_path(room));
# - extra positional args go to the query string (key = value);
# - named opts become query params, `anchor:` becomes the fragment;
# - `*_url` = origin + `*_path`; origin is the request's `origin`
#   method when the including context has one (controllers), then
#   `jb_origin` (Jbuilder partials), then `default_url_origin`.
module CRails::Routes::UrlHelpers
  # Route set the generated helpers resolve against. The application
  # (railties_cr) points this at `CRails.application.routes` at boot;
  # specs assign their own. action_pack_cr cannot reach CRails.application
  # itself (railties_cr depends on action_pack_cr, not vice versa).
  class_property route_set : RouteSet?

  # Fallback origin for `*_url` outside a request context (jobs,
  # Jbuilder partials) — the `default_url_options` host analogue.
  class_property default_url_origin : String = "http://localhost"

  macro method_missing(call)
    {% name = call.name.stringify %}
    {% if name.ends_with?("_path") || name.ends_with?("_url") %}
      # Generated signature ignores call.args' restrictions on purpose:
      # helpers take any positional mix plus named query params.
      def {{call.name.id}}(*args, **opts) : String
        __crails_url_helper({{name}}, args, opts)
      end
    {% else %}
      {% raise "Undefined method #{name} in #{@type} (DEBUG): route helpers are generated only for names ending in _path/_url" %}
    {% end %}
  end

  # Shared runtime of the generated methods. Defined on the including
  # instance so `*_url` can ask the request context for its origin.
  # Public so non-controller contexts (Jbuilder partials — their class
  # cannot include this module: the method_missing macro here would shadow
  # Jbuilder's DSL) can delegate through a small helper context.
  def __crails_url_helper(name : String, args, opts) : String
    set = UrlHelpers.route_set ||
      raise ArgumentError.new("CRails::Routes::UrlHelpers.route_set is not set (assign CRails.application.routes at boot)")
    # `*_url`/`*_path` helpers share one route name (the suffix is cut)
    route_name = name.ends_with?("_url") ? name.rchop("_url") : name.rchop("_path")
    if (direct = set.direct_routes[route_name]?)
      options = {} of String => RouteArg
      opts.each { |key, value| options[key.to_s] = value }
      arg : DirectArg? = args.first?.try { |a| DirectArgBox.new(a) }
      path = direct.call(arg, options)
      # a direct block may return a full URL (route_for with an absolute
      # base) — don't double-prefix it
      return path if name.ends_with?("_url") && path.starts_with?("http")
      return name.ends_with?("_url") ? __crails_url_origin + path : path
    end
    values = [] of String
    args.each { |arg| values << UrlHelpers.__to_param(arg) }
    path = UrlHelpers.__append_query(set.path_for(route_name, values), opts)
    name.ends_with?("_url") ? __crails_url_origin + path : path
  end

  # Controllers expose `origin` (scheme://host of the request), usually
  # defined on the application's ApplicationController — i.e. an ANCESTOR
  # of the concrete controller — and Jbuilder partials carry `jb_origin`;
  # everything else falls back to the configured default (jobs, tests).
  # The check is compile-time and walks the ancestor chain: a dead
  # `origin` branch would otherwise trip method_missing in contexts
  # that don't define it (`@type.methods` alone lists only the type's
  # own methods, missing inherited ones).
  private def __crails_url_origin : String
    {% begin %}
      {% origin_here = @type.methods.any? { |m| m.name.stringify == "origin" } ||
                       @type.ancestors.any? { |t| t.methods.any? { |m| m.name.stringify == "origin" } } %}
      {% jb_origin_here = @type.methods.any? { |m| m.name.stringify == "jb_origin" } ||
                          @type.ancestors.any? { |t| t.methods.any? { |m| m.name.stringify == "jb_origin" } } %}
      {% if origin_here %}
        origin.to_s
      {% elsif jb_origin_here %}
        jb_origin.to_s
      {% else %}
        UrlHelpers.default_url_origin
      {% end %}
    {% end %}
  end

  # Rails `to_param` semantics: objects may customize their URL
  # representation; everything else goes through `to_s`.
  def self.__to_param(arg) : String
    arg.responds_to?(:to_param) ? arg.to_param : arg.to_s
  end

  # Appends the named opts as a query string (nil values are SKIPPED, as
  # in Rails' url_for; `anchor:` becomes the fragment). Shared by the
  # generated `*_path`/`*_url` helpers and `route_for`.
  def self.__append_query(path : String, opts) : String
    anchor = nil
    query = [] of Tuple(String, String)
    opts.each do |key, value|
      next if value.nil?
      if key.to_s == "anchor"
        anchor = __to_param(value)
      else
        query << {key.to_s, __to_param(value)}
      end
    end
    unless query.empty?
      qs = query.map { |k, v| "#{URI.encode_www_form(k)}=#{URI.encode_www_form(v)}" }.join("&")
      path += (path.includes?('?') ? "&" : "?") + qs
    end
    path += "#" + URI.encode_www_form(anchor) if anchor
    path
  end

  # `route_for :name, *args, **opts` — the runtime behind the top-level
  # `route_for` (what `direct` blocks call). Builds the named route's
  # path from the positional args and appends the opts as the query.
  def self.route_for(name : String | Symbol, args : Tuple, opts) : String
    set = route_set ||
      raise ArgumentError.new("CRails::Routes::UrlHelpers.route_set is not set (assign CRails.application.routes at boot)")
    values = [] of String
    args.each { |arg| values << __to_param(arg) }
    __append_query(set.path_for(name.to_s, values), opts)
  end

  # Polymorphic model→path (the Rails polymorphic_path analogue for
  # ActionView::FormModel arrays): computes the named route from the
  # models' names + persisted? state and fills the dynamic segments
  # with the models' `to_param`s —
  #   [room, message(persisted)] → room_message_path(room, message)
  #   [room, Message.new]        → room_messages_path(room)
  #   [message(persisted)]       → message_path(message)
  #   [Message.new]              → messages_path
  # action_view_cr's form_with calls this through
  # FormHelper.polymorphic_path, wired here by railties_cr at boot —
  # action_view_cr cannot reach the route set itself (the dependency
  # runs action_pack_cr → action_view_cr, not the other way).
  def self.polymorphic_path(models : Array(ActionView::FormModel)) : String
    set = route_set ||
      raise ArgumentError.new("CRails::Routes::UrlHelpers.route_set is not set (assign CRails.application.routes at boot)")
    raise ArgumentError.new("polymorphic_path needs at least one model") if models.empty?
    last = models.last
    # explicit loop, not `map(&.form_model_name)`: the block shorthand
    # fails return-type inference for the abstract FormModel method
    # when instantiated through a proc (railties boot wiring)
    names = [] of String
    models.each { |m| names << m.form_model_name }
    if last.form_persisted?
      route_name = names.join("_")
      values = models.map { |m| UrlHelpers.__to_param(m) }
    else
      route_name = (names[0...-1] + [names.last.pluralize]).join("_")
      values = models[0...-1].map { |m| UrlHelpers.__to_param(m) }
    end
    set.path_for(route_name, values)
  end
end

# Top-level `route_for` — the scope `direct` blocks in config/routes.cr
# see. Captured blocks don't inherit the `with drawer yield` receiver, so
# a bare `route_for` inside a block cannot resolve against the Drawer;
# a top-level method (Crystal's kernel-method equivalent) is the only
# scope both the routes file and the app see.
def route_for(name : String | Symbol, *args, **opts) : String
  CRails::Routes::UrlHelpers.route_for(name, args, opts)
end
