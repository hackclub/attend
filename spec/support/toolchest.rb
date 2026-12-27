# Toolchest's own RSpec helpers: `call_tool` dispatches through the real MCP
# router (scope filtering, before_actions, rescue_from and all) for specs
# tagged `type: :toolbox`.
require "toolchest/rspec"

# A tool call sets Current.user and Current.event, and nothing clears them
# between examples the way Rails does between requests: rails_helper resets
# Current after every example.
