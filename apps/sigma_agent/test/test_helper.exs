ExUnit.start(assert_receive_timeout: 5_000, exclude: [:plugin_child_cancellation])

Code.require_file("support/tool_fixtures.exs", __DIR__)
