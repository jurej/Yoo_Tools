# frozen_string_literal: true

module Yoo_Tools
  EXTENSION_NAME = 'Slope Overlay'
  ALIGN_TOOL_NAME = 'Align to Axis (Coplanar)'
  SLOPE_LINE_TOOL_NAME = 'Draw Line at Slope'
  ROUND_CORNER_TOOL_NAME = 'Round Corner'
  ADJUST_TEXTURE_TOOL_NAME = 'Adjust Textures (Copy UV)'
  DEBUG = true

  require_relative 'tool'
  require_relative 'align_tool'
  require_relative 'slope_line_tool'
  require_relative 'round_corner_tool'
  require_relative 'adjust_texture_tool'

  def self.activate_tool
    Sketchup.active_model.select_tool(Tool.new)
  end

  def self.activate_align_tool
    Sketchup.active_model.select_tool(AlignTool.new)
  end

  def self.activate_slope_line_tool
    Sketchup.active_model.select_tool(SlopeLineTool.new)
  end

  def self.activate_round_corner_tool
    Sketchup.active_model.select_tool(RoundCornerTool.new)
  end

  def self.activate_adjust_texture_tool
    Sketchup.active_model.select_tool(AdjustTextureTool.new)
  end

  def self.deactivate_tool
    Sketchup.active_model.select_tool(nil)
  end

  def self.active?
    tool = Sketchup.active_model.tools.active_tool
    tool.is_a?(Tool)
  end

  def self.safe_call(context)
    yield
  rescue Exception => e # rubocop:disable Lint/RescueException
    log_debug("[Yoo_Tools] #{context} failed: #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}")
    begin
      UI.messagebox("Yoo Tools error.\n\n#{e.class}: #{e.message}\n\nOpen Window → Ruby Console for details.")
    rescue StandardError
      nil
    end
  end

  def self.log_debug(message)
    return unless DEBUG

    begin
      puts(message)
    rescue StandardError
      nil
    end
  end

  # Absolute path to a UI asset (icon/cursor) shipped with the extension.
  def self.ui_asset(filename)
    File.join(__dir__, 'UI', filename)
  end

  # Build a UI::Command with icon, tooltip and status-bar text.
  def self.make_command(name, icon_file, status_text, &block)
    cmd = UI::Command.new(name, &block)
    icon = ui_asset(icon_file)
    if File.exist?(icon)
      cmd.small_icon = icon
      cmd.large_icon = icon
    end
    cmd.tooltip = name
    cmd.status_bar_text = status_text
    cmd
  end

  # Create the Yoo Tools toolbar with one button per tool.
  def self.create_toolbar
    toolbar = UI::Toolbar.new('Yoo Tools')

    slope_cmd = make_command(EXTENSION_NAME, 'icon_slope.svg',
                             'Toggle the slope overlay on the active model.') do
      safe_call('toggle tool (toolbar)') do
        active? ? deactivate_tool : activate_tool
      end
    end
    slope_cmd.set_validation_proc { active? ? MF_CHECKED : MF_UNCHECKED }
    toolbar.add_item(slope_cmd)

    toolbar.add_item(
      make_command(ALIGN_TOOL_NAME, 'icon_align.svg',
                   'Align coplanar faces/edges to an axis.') do
        safe_call('Align tool (toolbar)') { activate_align_tool }
      end
    )

    toolbar.add_item(
      make_command(SLOPE_LINE_TOOL_NAME, 'icon_slope_line.svg',
                   'Draw a line at a defined slope/angle.') do
        safe_call('Slope line tool (toolbar)') { activate_slope_line_tool }
      end
    )

    toolbar.add_item(
      make_command(ROUND_CORNER_TOOL_NAME, 'icon_round_corner.svg',
                   'Round off a corner with a given radius.') do
        safe_call('Round Corner tool (toolbar)') { activate_round_corner_tool }
      end
    )

    toolbar.add_item(
      make_command(ADJUST_TEXTURE_TOOL_NAME, 'icon_texture.svg',
                   'Copy UV mapping from one face to others.') do
        safe_call('Adjust Texture tool (toolbar)') { activate_adjust_texture_tool }
      end
    )

    toolbar.restore
    toolbar
  end

  unless file_loaded?(__FILE__)
    safe_call('menu registration') do
      plugins_menu = UI.menu('Plugins')
      plugins_menu.add_item(EXTENSION_NAME) do
        safe_call('toggle tool (Plugins menu)') do
          if active?
            deactivate_tool
          else
            activate_tool
          end
        end
      end
      plugins_menu.add_item(ALIGN_TOOL_NAME) do
        safe_call('Align tool (Plugins menu)') { activate_align_tool }
      end
      plugins_menu.add_item(SLOPE_LINE_TOOL_NAME) do
        safe_call('Slope line tool (Plugins menu)') { activate_slope_line_tool }
      end
      plugins_menu.add_item(ROUND_CORNER_TOOL_NAME) do
        safe_call('Round Corner tool (Plugins menu)') { activate_round_corner_tool }
      end
      plugins_menu.add_item(ADJUST_TEXTURE_TOOL_NAME) do
        safe_call('Adjust Texture tool (Plugins menu)') { activate_adjust_texture_tool }
      end

      UI.add_context_menu_handler do |menu|
        yoo_menu = menu.add_submenu('Yoo_Tools')
        yoo_menu.add_item(EXTENSION_NAME) do
          safe_call('toggle tool (context menu)') do
            if active?
              deactivate_tool
            else
              activate_tool
            end
          end
        end
        yoo_menu.add_item(ALIGN_TOOL_NAME) do
          safe_call('Align tool (context menu)') { activate_align_tool }
        end
        yoo_menu.add_item(SLOPE_LINE_TOOL_NAME) do
          safe_call('Slope line tool (context menu)') { activate_slope_line_tool }
        end
        yoo_menu.add_item(ROUND_CORNER_TOOL_NAME) do
          safe_call('Round Corner tool (context menu)') { activate_round_corner_tool }
        end
        yoo_menu.add_item(ADJUST_TEXTURE_TOOL_NAME) do
          safe_call('Adjust Texture tool (context menu)') { activate_adjust_texture_tool }
        end
      end
    end

    safe_call('toolbar registration') { create_toolbar }

    file_loaded(__FILE__)
  end
end
