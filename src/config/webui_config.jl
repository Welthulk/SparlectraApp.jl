# Copyright 2023-2026 Udo Schmitz
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# file: src/config/webui_config.jl
# purpose: the webui configuration section: WebUIConfig, its YAML parser and
#          validators; registered with the core through
#          register_config_section! (moved from src/config/configuration.jl)

"""
    WebUIConfig

Web UI presentation preferences that are not part of the solver/API contract.
"""
Base.@kwdef struct WebUIConfig
  show_case_settings_notice::Bool = true
  # How far the operation log reaches back. Every Web UI start drops entries
  # older than this; 0 keeps only the current session. The environment
  # variable SPARLECTRA_WEBUI_OPERATION_LOG_RETENTION_DAYS still wins, for
  # headless runs that never read this file.
  operation_log_retention_days::Int = 10
  # Base URL of the published documentation the help icons open (the Web UI
  # carries no documentation of its own). Override for a local docs build,
  # the dev site or a pinned version folder. A link only, never fetched.
  docs_base_url::String = "https://welthulk.github.io/Sparlectra.jl/"
  # Size (pixels) of the app window the Web UI opens, and its position once
  # Stop Web UI has saved one (nothing = the browser places the window).
  # Stop Web UI writes the current size and position here unless the window
  # is minimized; Ctrl+C and close(server) write nothing.
  window_width::Int = 1500
  window_height::Int = 950
  window_x::Union{Nothing,Int} = nothing
  window_y::Union{Nothing,Int} = nothing
  # Remote mode (start with --remote or start_sparlectra_webui(remote = true)).
  # ssh: the server stays on 127.0.0.1 and the user connects through an SSH
  # tunnel. Without a token every user with a login on the host and every
  # local process can open 127.0.0.1:<port>; remote_ssh_require_token = true
  # asks for the access token in this mode too. direct: the server binds
  # remote_bind_address and asks for the access token; the traffic is plain
  # HTTP. An empty token makes the server generate one at every start.
  remote_mode::Symbol = :ssh
  remote_bind_address::String = "0.0.0.0"
  remote_port::Int = 8080
  remote_access_token::String = ""
  remote_ssh_require_token::Bool = false
end

const WEBUI_REMOTE_MODES = [:ssh, :direct]

# A configured access token goes into a URL and a cookie, so it is limited to
# characters both carry unescaped; 16 characters is the floor for a secret
# that guards a server on the network. The YAML reader types an unquoted
# scalar: a token of digits comes back as a number (leading zeros lost), so
# anything but text is refused with the hint to quote it.
function _validate_webui_access_token(token)::String
  token === nothing && return ""
  token isa AbstractString || throw(ArgumentError("webui.remote_access_token must be text, the configuration gives a value of type $(typeof(token)) (the value is not shown, it is a secret). Write the token in quotes, for example remote_access_token: \"0123456789abcdef\": unquoted digits are read as a number."))
  isempty(token) && return ""
  occursin(r"^[A-Za-z0-9._~-]{16,}$", token) || throw(ArgumentError("webui.remote_access_token must be empty (generated at start) or at least 16 characters of A-Z, a-z, 0-9, '.', '_', '~', '-'."))
  return String(token)
end

function WebUIConfig(raw::AbstractDict)
  merged = _merged_section(raw, "webui")
  return WebUIConfig(
    show_case_settings_notice = _as_bool_cfg(_raw_get(merged, "show_case_settings_notice", true)),
    operation_log_retention_days = Int(_validate_nonnegative("webui.operation_log_retention_days", _as_int_cfg(_raw_get(merged, "operation_log_retention_days", 10)))),
    docs_base_url = String(_as_string_cfg(_raw_get(merged, "docs_base_url", "https://welthulk.github.io/Sparlectra.jl/"))),
    window_width = Int(_validate_positive("webui.window_width", _as_int_cfg(_raw_get(merged, "window_width", 1500)))),
    window_height = Int(_validate_positive("webui.window_height", _as_int_cfg(_raw_get(merged, "window_height", 950)))),
    window_x = _as_optional_int_cfg(_raw_get(merged, "window_x", nothing)),
    window_y = _as_optional_int_cfg(_raw_get(merged, "window_y", nothing)),
    remote_mode = _validate_allowed_symbol("webui.remote_mode", _as_symbol_cfg(_raw_get(merged, "remote_mode", :ssh)), WEBUI_REMOTE_MODES),
    remote_bind_address = _validate_webui_bind_address(_raw_get(merged, "remote_bind_address", "0.0.0.0")),
    remote_port = _validate_webui_port("webui.remote_port", _as_int_cfg(_raw_get(merged, "remote_port", 8080))),
    remote_access_token = _validate_webui_access_token(_raw_get(merged, "remote_access_token", nothing)),
    remote_ssh_require_token = _as_bool_cfg(_raw_get(merged, "remote_ssh_require_token", false)),
  )
end

# The address syntax is checked when the server binds (the application owns
# the socket layer); here an empty value is refused, and a value that is not
# text: the YAML reader takes an unquoted ::1 or :: for a Symbol (":1", ":").
# The message shows such a Symbol as written in the file (::1), not as its
# repr (:(:) for ::).
function _validate_webui_bind_address(x)::String
  shown = x isa Symbol ? string(":", x) : repr(x)
  x === nothing || x isa AbstractString || throw(ArgumentError("webui.remote_bind_address must be text, the configuration gives a value of type $(typeof(x)) ($(shown)). Write the address in quotes, for example remote_bind_address: \"::1\": an unquoted ::1 or :: is not read as text."))
  address = x === nothing ? "" : strip(x)
  isempty(address) && throw(ArgumentError("webui.remote_bind_address must not be empty; use 0.0.0.0 for every interface or the address of one."))
  return String(address)
end

function _validate_webui_port(name::AbstractString, port::Int)::Int
  1 <= port <= 65535 || throw(ArgumentError("$(name) must be between 1 and 65535; got $(port)."))
  return port
end
