# frozen_string_literal: true

# 使用已安装的 fastlane/gym；只替换 Xcode 构建、签名和网络，不构建 App。
require "minitest/autorun"
require "tmpdir"
require "fastlane"
require "gym"
require "yaml"
require "rexml/document"
require "open3"
require "sigh"
require "sigh/manager"
require "uri"
require "cgi"

Fastlane.load_actions

ROOT = File.expand_path("../..", __dir__)
UI = FastlaneCore::UI
SYNTHETIC_ENDPOINT = "https://example-pr09-log-sentinel.invalid/example-container".freeze
SYNTHETIC_SAS = "sv=2023-11-03&sr=c&si=example-pr09-create-only&spr=https&sig=FAKE%2BPR09%2Fsentinel%3D".freeze

# 外部工具故意在 -quiet 下仍输出设置/错误，验证重定向及失败日志重放。
SYNTHETIC_XCODE_TOOL = <<~'RUBY'.freeze
  require "json"
  require "shellwords"
  require "cgi"
  require "fileutils"
  if File.basename($PROGRAM_NAME) == "xcodebuild"
    File.open(ENV.fetch("EXAMPLE_COMMANDS"), "a") { |log| log.puts(JSON.generate(ARGV)) }
    stage = if ARGV.include?("-resolvePackageDependencies")
              "resolve"
            elsif ARGV.include?("-showBuildSettings")
              "settings"
            elsif ARGV.include?("archive")
              "archive"
            elsif ARGV.include?("-exportArchive")
              "export"
            elsif ARGV == ["-version"]
              puts "Xcode 26.0\nBuild version 17A000"
              exit
            else
              abort "Unexpected synthetic xcodebuild invocation"
            end
    if ARGV.include?("-xcconfig")
      values = File.readlines(ARGV.fetch(ARGV.index("-xcconfig") + 1)).map do |line|
        line.split(" = ", 2).last.strip.gsub("/$()/", "//")
      end
      values.each do |value|
        [value, Shellwords.escape(value), CGI.escape(value), CGI.escapeURIComponent(value),
         CGI.unescape(value)].uniq.each do |form|
          puts "    EXAMPLE_SETTING = #{form}"
          warn "error: synthetic diagnostic #{form}"
        end
      end
    end
    puts "    PRODUCT_NAME = example-pr09"
    puts "    EXECUTABLE_NAME = example-pr09"
    puts "    SUPPORTED_PLATFORMS = macosx iphoneos iphonesimulator"
    puts "    PLATFORM_NAME = macosx"
    puts "    PRODUCT_TYPE = com.apple.product-type.application"
    puts "    SDKROOT = example-macosx"
    exit 65 if ENV["EXAMPLE_FAILURE"] == stage
    if stage == "archive"
      path = ARGV.fetch(ARGV.index("-archivePath") + 1)
      FileUtils.mkdir_p(File.join(path, "Products/Applications/example-pr09.app"))
    elsif stage == "export"
      path = ARGV.fetch(ARGV.index("-exportPath") + 1)
      File.write(File.join(path, "example-pr09.pkg"), "synthetic package; not an application")
    end
  elsif !%w[security xattr xcpretty].include?(File.basename($PROGRAM_NAME))
    abort "Unexpected synthetic tool"
  end
RUBY

def telemetry_step(name)
  YAML.load_file(File.join(ROOT, ".github/workflows/testflight.yml"))
      .fetch("jobs").fetch("release").fetch("steps").find { |step| step["name"] == name }
end

def prepare_synthetic_telemetry(directory)
  path = File.join(directory, "example telemetry.xcconfig")
  output, status = Open3.capture2e(
    { "RUNNER_TEMP" => directory, "GITHUB_WORKSPACE" => ROOT,
      "TELEMETRY_XCCONFIG_PATH" => path,
      "TELEMETRY_BLOB_ENDPOINT" => SYNTHETIC_ENDPOINT, "TELEMETRY_BLOB_SAS" => SYNTHETIC_SAS },
    "bash", "-c", telemetry_step("Prepare telemetry xcconfig").fetch("run")
  )
  raise "Synthetic telemetry preparation failed" unless status.success?
  [path, output]
end

class FixtureProject < FastlaneCore::Project
  def initialize(platform)
    @platform = platform
    project = Xcodeproj::Project.open(File.join(ROOT, "VoxPocket/VoxPocket.xcodeproj"))
    target = project.targets.find { |item| item.name == "VoxPocket" }
    @settings = target.build_configurations.find { |item| item.name == "Release" }.build_settings
  end

  def build_settings(key:)
    {
      "SUPPORTED_PLATFORMS" => @settings.fetch("SUPPORTED_PLATFORMS"),
      "SUPPORTS_MACCATALYST" => @settings["SUPPORTS_MACCATALYST"],
      "PLATFORM_NAME" => @platform,
      "PRODUCT_TYPE" => "com.apple.product-type.application"
    }[key]
  end
end

# 保留真实 Runner.run、平台分类、move_ipa/move_pkg 与包查找逻辑。
class FixtureRunner < Gym::Runner
  def build_app; end
  def verify_archive; end
  def fix_generic_archive; end
  def package_app; end
  def compress_and_move_dsym; end
  def copy_mac_app; end
  def move_manifest; end
  def move_app_thinning; end
  def move_app_thinning_size_report; end
  def move_apps_folder; end
  def move_asset_packs; end
  def move_appstore_info; true; end
end

class FixtureLane < Fastlane::FastFile
  attr_reader :build_options, :upload_options, :distributed, :build_number_options, :requested_build_platform
  attr_reader :telemetry_path, :telemetry_remaining, :prepare_output
  attr_accessor :build_failure, :upload_failure, :before_build

  def initialize(artifact, stub_build_number: true)
    super(File.join(ROOT, "fastlane/Fastfile"))
    @artifact = artifact
    define_singleton_method(:asc_api_key) { { key_id: "test", issuer_id: "test", key: "test" } }
    define_singleton_method(:regenerate_project) {}
    if stub_build_number
      define_singleton_method(:next_build_number) do |_, platform: "ios"|
        @requested_build_platform = platform
        40
      end
    end
    define_singleton_method(:distribute_to_internal) { |*args| @distributed = args }
  end

  def build_app(**options)
    @build_options = options
    @before_build&.call(options)
    raise @build_failure if @build_failure
    @artifact
  end

  def upload_to_testflight(**options)
    raise @upload_failure if @upload_failure
    @upload_options = options
  end

  def latest_testflight_build_number(**options)
    @build_number_options = options
    40
  end

  def run(platform, telemetry_path: :synthetic, runner_temp: nil)
    return runner.execute(:beta, platform) unless platform == :mac
    if telemetry_path == :synthetic
      Dir.mktmpdir("example-pr09-lane-") do |directory|
        path, @prepare_output = prepare_synthetic_telemetry(File.realpath(directory))
        execute_mac(path, File.realpath(directory))
      end
    else
      execute_mac(telemetry_path, runner_temp)
    end
  end

  def execute_mac(path, directory)
    previous = ENV.values_at("TELEMETRY_XCCONFIG_PATH", "RUNNER_TEMP")
    @telemetry_path = path
    ENV["TELEMETRY_XCCONFIG_PATH"] = path
    ENV["RUNNER_TEMP"] = directory
    begin
      runner.execute(:beta, :mac)
    ensure
      @telemetry_remaining = path && File.exist?(path)
      ENV["TELEMETRY_XCCONFIG_PATH"], ENV["RUNNER_TEMP"] = previous
    end
  end
end

class TestFlightPackagingTests < Minitest::Test
  def setup
    @directory = Dir.mktmpdir("voxpocket-package-test-")
    @orig_sigh_name = ENV["SIGH_NAME"]
    @orig_sigh_uuid = ENV["SIGH_UUID"]
    @orig_lane_context = Fastlane::Actions.lane_context.dup
    Fastlane::Actions.lane_context.clear
    ENV.delete("SIGH_NAME")
    ENV.delete("SIGH_UUID")

    # Default Sigh::Manager.start stub publishes standard fixture values
    Sigh::Manager.define_singleton_method(:start) do
      ENV["SIGH_NAME"] = "fixture-profile"
      ENV["SIGH_UUID"] = "fixture-uuid-12345"
      "path/to/profile"
    end
  end

  def teardown
    FileUtils.remove_entry(@directory)
    Fastlane::Actions.lane_context.clear
    Fastlane::Actions.lane_context.merge!(@orig_lane_context)
    if @orig_sigh_name.nil?
      ENV.delete("SIGH_NAME")
    else
      ENV["SIGH_NAME"] = @orig_sigh_name
    end
    if @orig_sigh_uuid.nil?
      ENV.delete("SIGH_UUID")
    else
      ENV["SIGH_UUID"] = @orig_sigh_uuid
    end
  end

  def artifact(name)
    path = File.join(@directory, name)
    File.write(path, "fixture, not a signed application")
    path
  end

  def run_gym(options, extension)
    exported = File.join(@directory, "export")
    FileUtils.mkdir_p(exported)
    File.write(File.join(exported, "VoxPocket.#{extension}"), "fixture")
    # 跳过会运行 xcodebuild -showBuildSettings 的 config setter，仅注入边界输入。
    Gym.instance_variable_set(:@config, options.merge(
      output_directory: File.join(@directory, "output"), output_name: "VoxPocket"
    ))
    Gym.cache = { temporary_output_path: exported }
    Gym.project = FixtureProject.new(extension == "pkg" ? "macosx" : "iphoneos")
    FixtureRunner.new.run
  end

  def test_destination_alone_reproduces_real_ipa_invalid_failure
    error = assert_raises(FastlaneCore::Interface::FastlaneBuildFailure) do
      run_gym({ destination: "generic/platform=macOS" }, "pkg")
    end
    assert_equal "IPA invalid", error.message
  end

  def test_mac_lane_routes_exported_package_through_real_gym
    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    lane.run(:mac)
    result = run_gym(lane.build_options, "pkg")
    assert_equal ".pkg", File.extname(result)
    assert File.file?(result)
  end

  def test_ios_lane_still_routes_ipa
    lane = FixtureLane.new(artifact("VoxPocket.ipa"))
    lane.run(:ios)
    result = run_gym(lane.build_options, "ipa")
    assert_equal ".ipa", File.extname(result)
    assert File.file?(result)
    refute lane.build_options.key?(:xcconfig)
  end

  def test_mac_upload_uses_exact_built_package_and_platform
    pkg = artifact("VoxPocket.pkg")
    lane = FixtureLane.new(pkg)
    lane.run(:mac)
    assert_equal pkg, lane.upload_options[:pkg]
    assert_equal "osx", lane.upload_options[:app_platform]
    refute lane.upload_options.key?(:ipa)
    assert_nil lane.distributed
    assert_equal "osx", lane.requested_build_platform
  end

  def test_upload_lanes_leave_group_distribution_to_app_store_connect
    { mac: "pkg", ios: "ipa" }.each do |platform, extension|
      lane = FixtureLane.new(artifact("VoxPocket.#{extension}"))
      lane.run(platform)
      assert_nil lane.distributed, "#{platform} must not manually assign beta groups"
      assert_equal false, lane.upload_options[:skip_waiting_for_build_processing]
      assert_equal true, lane.upload_options[:skip_submission]
      assert_equal false, lane.upload_options[:distribute_external]
      refute lane.upload_options.key?(:groups)
    end
  end

  def test_mac_build_number_looks_up_macos_across_versions
    lane = FixtureLane.new(nil, stub_build_number: false)
    assert_equal 41, lane.next_build_number(:fixture_key, platform: "osx")
    assert_equal "osx", lane.build_number_options[:platform]
    refute lane.build_number_options.key?(:version)
  end

  def test_mac_rejects_missing_or_wrong_artifact_before_upload
    [nil, File.join(@directory, "missing.pkg"), artifact("wrong.ipa")].each do |path|
      lane = FixtureLane.new(path)
      assert_raises(FastlaneCore::Interface::FastlaneError) { lane.run(:mac) }
      assert_nil lane.upload_options
      assert_nil lane.distributed
    end
  end

  def test_workflow_supports_macos_and_ios_and_defaults_to_macos
    workflow = YAML.load_file(File.join(ROOT, ".github/workflows/testflight.yml"))
    events = workflow.fetch("on") { workflow.fetch(true) }
    selection = events.fetch("workflow_dispatch").fetch("inputs").fetch("platform")
    assert_equal "macos", selection.fetch("default")
    assert_equal %w[macos ios], selection.fetch("options")
    steps = workflow.fetch("jobs").fetch("release").fetch("steps")
    conditions = steps.to_h { |step| [step["name"], step["if"]] }
    assert_equal "steps.gate.outputs.release == 'true' && steps.gate.outputs.platform == 'ios'",
                 conditions.fetch("fastlane iOS beta")
    assert_equal "steps.gate.outputs.release == 'true' && steps.gate.outputs.platform == 'macos'",
                 conditions.fetch("fastlane macOS beta")
    assert_equal "steps.gate.outputs.release == 'true'",
                 conditions.fetch("Move last-released tag")
    gate = steps.find { |step| step["id"] == "gate" }
    assert_equal "${{ inputs.platform || 'macos' }}", gate.fetch("env").fetch("RELEASE_PLATFORM")
    assert_includes gate.fetch("run"), 'TAG_NAME="testflight/${RELEASE_PLATFORM}-last-released"'
    tag_step = steps.find { |step| step["name"] == "Move last-released tag" }
    assert_includes tag_step.fetch("run"), "testflight/macos-last-released"
    refute_includes tag_step.fetch("run"), "refs/tags/testflight/last-released"
  end

  def test_shared_scheme_does_not_force_ios_widget_into_macos_archive
    scheme = REXML::Document.new(File.read(File.join(
      ROOT, "VoxPocket/VoxPocket.xcodeproj/xcshareddata/xcschemes/VoxPocket.xcscheme"
    )))
    entries = REXML::XPath.match(scheme, "//BuildActionEntry[@buildForArchiving='YES']/BuildableReference")
    assert_equal ["VoxPocket"], entries.map { |entry| entry.attributes["BlueprintName"] }
    assert_equal "YES", REXML::XPath.first(scheme, "//BuildAction").attributes["buildImplicitDependencies"]
  end

  def test_release_gate_rejects_invalid_platforms_and_accepts_macos_and_ios
    workflow = YAML.load_file(File.join(ROOT, ".github/workflows/testflight.yml"))
    gate = workflow.fetch("jobs").fetch("release").fetch("steps").find { |step| step["id"] == "gate" }
    script = gate.fetch("run").gsub("${{ github.event.inputs.force }}", "false")
    %w[ios all invalid macos].each do |platform|
      output_path = File.join(@directory, "output-#{platform}")
      File.write(output_path, "")
      output, status = Open3.capture2e(
        { "RELEASE_PLATFORM" => platform, "GITHUB_OUTPUT" => output_path },
        "bash", "-c", script, chdir: ROOT
      )
      if %w[macos ios].include?(platform)
        assert status.success?, output
        assert_includes File.read(output_path), "latest="
        assert_includes File.read(output_path), "platform=#{platform}"
      else
        refute status.success?
        assert_includes output, "only macos or ios is allowed."
        assert_empty File.read(output_path)
      end
    end
  end

  def test_widget_is_still_an_ios_only_app_dependency
    spec = YAML.load_file(File.join(ROOT, "VoxPocket/project.yml"))
    dependency = spec.fetch("targets").fetch("VoxPocket").fetch("dependencies")
                     .find { |item| item["target"] == "VoxPocketWidgetExtension" }
    refute_nil dependency
    assert_equal "iOS", dependency.fetch("platformFilter")
    assert_equal "iOS", spec.fetch("targets").fetch("VoxPocketWidgetExtension").fetch("platform")
    assert_equal ["VoxPocket"], spec.fetch("schemes").fetch("VoxPocket").fetch("build").fetch("targets").keys
  end

  def test_keyboard_extension_is_ios_only_and_uses_manual_profile_mapping
    spec = YAML.load_file(File.join(ROOT, "VoxPocket/project.yml"))
    dependency = spec.fetch("targets").fetch("VoxPocket").fetch("dependencies")
                     .find { |item| item["target"] == "VoxPocketKeyboardExtension" }
    refute_nil dependency
    assert_equal "iOS", dependency.fetch("platformFilter")

    keyboard = spec.fetch("targets").fetch("VoxPocketKeyboardExtension")
    assert_equal "iOS", keyboard.fetch("platform")
    assert_equal "app-extension", keyboard.fetch("type")
    assert_equal "com.leepepe.voxpocket.keyboard", keyboard.fetch("settings").fetch("base").fetch("PRODUCT_BUNDLE_IDENTIFIER")
    release_settings = keyboard.fetch("settings").fetch("configs").fetch("Release")
    assert_equal "Manual", release_settings.fetch("CODE_SIGN_STYLE")
    assert_equal "Apple Distribution", release_settings.fetch("CODE_SIGN_IDENTITY")
    assert_equal "$(VOXPOCKET_KEYBOARD_PROFILE_SPECIFIER)", release_settings.fetch("PROVISIONING_PROFILE_SPECIFIER")

    lane = FixtureLane.new(artifact("VoxPocket.ipa"))
    lane.run(:ios)
    assert_includes lane.build_options[:xcargs], "VOXPOCKET_KEYBOARD_PROFILE_SPECIFIER="
    refute_nil lane.build_options.dig(:export_options, :provisioningProfiles, "com.leepepe.voxpocket.keyboard")
  end

  def test_keyboard_ipc_product_is_statically_linked_to_prevent_ios_dyld_launch_crash
    manifest = File.read(File.join(ROOT, "Packages/VoxInfrastructure/Package.swift"))
    keyboard_ipc_product = manifest[/\.library\(\s*name:\s*"KeyboardIPC".*?\)/m]
    refute_nil keyboard_ipc_product
    refute_includes keyboard_ipc_product, ".dynamic",
                    "KeyboardIPC must not be a dynamic library unless embedded into Frameworks"
  end

  def test_widget_ui_product_is_statically_linked_to_prevent_ios_dyld_launch_crash
    manifest = File.read(File.join(ROOT, "Packages/VoxPresentation/Package.swift"))
    widget_product = manifest[/\.library\(\s*name:\s*"WidgetUI".*?\)/m]
    refute_nil widget_product
    refute_includes widget_product, ".dynamic",
                    "WidgetUI must not be a dynamic library unless embedded into VoxPocket.app/Frameworks"
  end

  def test_mac_lane_fetches_forced_installed_profile_without_fixed_name
    captured_options = nil
    Sigh::Manager.define_singleton_method(:start) do
      captured_options = Sigh.config
      ENV["SIGH_NAME"] = "VoxPocket Mac App Store Fetched"
      ENV["SIGH_UUID"] = "uuid-fetched"
      "path/to/profile"
    end

    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    lane.run(:mac)

    assert_equal true, captured_options[:force]
    assert_equal false, captured_options[:skip_install]
    assert_equal "macos", captured_options[:platform]
    assert_nil captured_options[:provisioning_name]
    assert_equal "com.leepepe.voxpocket", captured_options[:app_identifier]
  end

  def test_mac_lane_fails_closed_when_profile_name_is_missing_or_blank
    Sigh::Manager.define_singleton_method(:start) do
      ENV.delete("SIGH_NAME")
      ENV["SIGH_UUID"] = "uuid-missing-name"
      "path/to/profile"
    end

    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    assert_raises(FastlaneCore::Interface::FastlaneError) { lane.run(:mac) }
    assert_nil lane.build_options, "build_app must not be called when profile name is missing"
    assert_nil lane.upload_options, "upload_to_testflight must not be called when profile name is missing"

    Sigh::Manager.define_singleton_method(:start) do
      ENV["SIGH_NAME"] = "   "
      ENV["SIGH_UUID"] = "uuid-blank-name"
      "path/to/profile"
    end

    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    assert_raises(FastlaneCore::Interface::FastlaneError) { lane.run(:mac) }
    assert_nil lane.build_options, "build_app must not be called when profile name is blank"
    assert_nil lane.upload_options, "upload_to_testflight must not be called when profile name is blank"
  end

  def test_mac_lane_passes_shell_escaped_profile_specifier_and_generic_installer
    Sigh::Manager.define_singleton_method(:start) do
      ENV["SIGH_NAME"] = "VoxPocket App Store 2026 (Special)"
      ENV["SIGH_UUID"] = "uuid-distinct-1234"
      "path/to/profile"
    end

    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    lane.run(:mac)

    assert_includes lane.build_options[:xcargs], "VOXPOCKET_MAC_PROFILE_SPECIFIER=VoxPocket\\ App\\ Store\\ 2026\\ \\(Special\\)"
    assert_equal "Mac Installer Distribution", lane.build_options.dig(:export_options, :installerSigningCertificate)
    assert_equal "VoxPocket App Store 2026 (Special)", lane.build_options.dig(:export_options, :provisioningProfiles, "com.leepepe.voxpocket")
    # Verify that the action return value (UUID) is distinct and was not mistakenly used as the profile display name
    refute_includes lane.build_options[:xcargs], "uuid-distinct-1234"
  end

  def assert_no_sentinels(text)
    [SYNTHETIC_ENDPOINT, SYNTHETIC_SAS].each do |value|
      [value, Shellwords.escape(value), CGI.escape(value), CGI.escapeURIComponent(value),
       URI::DEFAULT_PARSER.unescape(value)].uniq.each do |form|
        refute_includes text, form
      end
    end
  end

  def with_synthetic_xcode_tools
    tools = File.join(@directory, "example-tools")
    FileUtils.mkdir_p(tools)
    %w[xcodebuild security xattr xcpretty].each do |name|
      path = File.join(tools, name)
      File.write(path, "#!#{RbConfig.ruby}\n" + SYNTHETIC_XCODE_TOOL)
      File.chmod(0o700, path)
    end
    keys = %w[PATH EXAMPLE_COMMANDS EXAMPLE_FAILURE]
    previous = ENV.values_at(*keys)
    verbose = FastlaneCore::Globals.verbose?
    ENV["PATH"] = tools + File::PATH_SEPARATOR + ENV.fetch("PATH")
    ENV["EXAMPLE_COMMANDS"] = File.join(@directory, "example-commands.jsonl")
    spawn = FastlaneCore::FastlanePty.method(:spawn)
    export = "/usr/bin/xcrun #{Gym::PackageCommandGeneratorXcode7.wrap_xcodebuild.shellescape}"
    # 仅替换 export 的外部执行边界，真实命令生成/执行器及错误处理全部保留。
    FastlaneCore::FastlanePty.define_singleton_method(:spawn) do |command, &block|
      command = command.sub(export, File.join(tools, "xcodebuild").shellescape) if command.start_with?(export)
      spawn.call(command, &block)
    end
    yield
  ensure
    FastlaneCore::FastlanePty.define_singleton_method(:spawn, spawn) if spawn
    keys&.zip(previous || []).each { |key, value| ENV[key] = value }
    FastlaneCore::Globals.verbose = verbose unless verbose.nil?
  end

  # 保留真实 Manager、初始化、Project 检测、归档/export 和错误处理。
  def initialize_detect_and_archive(options)
    config = FastlaneCore::Configuration.create(Gym::Options.available_options, options.merge(
      project: File.join(ROOT, options.fetch(:project)),
      archive_path: File.join(@directory, "example.xcarchive"),
      buildlog_path: @directory, xcodebuild_formatter: ""
    ))
    result = Gym::Manager.new.work(config)
    assert_instance_of FastlaneCore::Project, Gym.project
    assert_equal "example-pr09", Gym.project.build_settings(key: "PRODUCT_NAME")
    assert_equal ".pkg", File.extname(result)
    assert File.file?(result)
  end

  def assert_safe_real_gym_run(failure)
    ENV["EXAMPLE_FAILURE"] = failure
    File.write(ENV.fetch("EXAMPLE_COMMANDS"), "")
    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    lane.before_build = method(:initialize_detect_and_archive)
    error = nil
    stdout, stderr = capture_subprocess_io do
      begin
        lane.run(:mac)
      rescue FastlaneCore::Interface::FastlaneError, FastlaneCore::Interface::FastlaneBuildFailure => exception
        error = exception
        warn exception.full_message
      end
    end
    command_log = File.read(ENV.fetch("EXAMPLE_COMMANDS"))
    commands = command_log.lines.map { |line| JSON.parse(line) }
    logs = Dir[File.join(@directory, "*.log")].map { |path| File.read(path) }.join
    assert_no_sentinels(stdout + stderr + logs + command_log + lane.prepare_output.to_s)
    assert_equal false, lane.telemetry_remaining
    if %w[resolve archive export].include?(failure)
      refute_nil error
      assert_nil lane.upload_options
    else
      assert_nil error
      refute_nil lane.upload_options
    end
    assert commands.any? { |args| args.include?("-resolvePackageDependencies") }
    commands.select { |args| args.include?("-resolvePackageDependencies") || args.include?("-showBuildSettings") }.each do |args|
      refute_includes args, "-xcconfig"
    end
    return if failure == "resolve"
    assert commands.any? { |args| args.include?("-showBuildSettings") }
    archive = commands.find { |args| args.include?("archive") }
    refute_nil archive
    assert_equal lane.telemetry_path, archive.fetch(archive.index("-xcconfig") + 1)
    assert_equal 1, archive.count("-xcconfig")
    assert_includes archive, "-quiet"
    return if failure == "archive"
    exported = commands.find { |args| args.include?("-exportArchive") }
    refute_nil exported
    refute_includes exported, "-xcconfig"
  end

  def test_real_gym_detection_and_archive_never_log_synthetic_settings
    with_synthetic_xcode_tools do
      [false, true].each do |verbose_output|
        FastlaneCore::Globals.verbose = verbose_output
        [nil, "resolve", "settings", "archive", "export"].each do |failure|
          assert_safe_real_gym_run(failure)
        end
      end
    end
  end

  def test_mac_release_logs_and_real_gym_arguments_contain_only_xcconfig_path
    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    lane.before_build = proc do |options|
      assert_equal 0o600, File.stat(lane.telemetry_path).mode & 0o7777
      refute options.key?(:xcconfig), "Project detection must not receive the secret xcconfig"
      build_command = Shellwords.split(options.fetch(:xcodebuild_command))
      assert_equal lane.telemetry_path, build_command.fetch(build_command.index("-xcconfig") + 1)
      refute_includes Shellwords.split(options.fetch(:xcargs)), "-xcconfig"
      assert_equal "Release", options[:configuration]
      assert_equal true, options[:suppress_xcode_output]
      assert_includes Shellwords.split(options[:xcargs]), "-quiet"
      contents = File.read(lane.telemetry_path)
      assert_includes contents, SYNTHETIC_ENDPOINT.sub("//", "/$()/")
      assert_includes contents, SYNTHETIC_SAS

      # 真实 Project/Gym 参数生成与配置表；只替换构建边界，不执行 xcodebuild。
      Gym.project = FastlaneCore::Project.new(options.merge(project: File.join(ROOT, options[:project])))
      Gym.instance_variable_set(:@config, options.merge(
        archive_path: File.join(@directory, "example.xcarchive"),
        buildlog_path: @directory, app_name: "example-pr09",
        xcodebuild_formatter: ""
      ))
      Gym.cache = {}
      command = Gym::BuildCommandGenerator.generate.join(" ")
      args = Shellwords.split(command)
      assert_equal lane.telemetry_path, args.fetch(args.index("-xcconfig") + 1)
      assert_equal 1, args.count("-xcconfig")
      assert_includes args, "-quiet"
      assert_includes command, "> /dev/null"
      assert_includes command, "> /dev/null 2>&1 -scheme"
      assert_no_sentinels(command)
      assert_no_sentinels(options.inspect)
      FastlaneCore::PrintTable.print_values(config: options, title: "Synthetic Release options")
      Gym::Runner.new.print_command([command], "Synthetic Release command")
    end
    stdout, stderr = capture_subprocess_io { lane.run(:mac) }
    assert_no_sentinels(stdout + stderr + lane.prepare_output)
    assert_equal false, lane.telemetry_remaining
    refute File.exist?(lane.telemetry_path)
    refute_nil lane.upload_options
  end

  def test_mac_cleanup_on_build_upload_failures_and_cancel_without_value_logs
    [:build, :upload, :cancel].each do |stage|
      lane = FixtureLane.new(artifact("VoxPocket.pkg"))
      failure = stage == :cancel ? Interrupt.new("example cancellation") : RuntimeError.new("example failure")
      if stage == :upload
        lane.upload_failure = failure
      else
        lane.build_failure = failure
      end
      stdout, stderr = capture_subprocess_io do
        assert_raises(failure.class) { lane.run(:mac) }
      end
      assert_equal false, lane.telemetry_remaining
      refute File.exist?(lane.telemetry_path)
      assert_nil lane.upload_options
      assert_no_sentinels(stdout + stderr + lane.prepare_output)
    end
  end

  def test_mac_rejects_missing_input_or_insecure_mode_before_archive
    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    assert_raises(FastlaneCore::Interface::FastlaneError) do
      lane.run(:mac, telemetry_path: nil, runner_temp: @directory)
    end
    assert_nil lane.build_options
    assert_nil lane.upload_options
    path, = prepare_synthetic_telemetry(File.realpath(@directory))
    File.chmod(0o644, path)
    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    stdout, stderr = capture_subprocess_io do
      error = assert_raises(FastlaneCore::Interface::FastlaneError) do
        lane.run(:mac, telemetry_path: path, runner_temp: File.realpath(@directory))
      end
      assert_includes error.message, "mode 0600"
    end
    assert_nil lane.build_options
    assert_nil lane.upload_options
    refute File.exist?(path)
    assert_no_sentinels(stdout + stderr)
  end

  def test_mac_rejects_symlink_and_file_outside_runner_temp_without_deleting_target
    path, = prepare_synthetic_telemetry(File.realpath(@directory))
    link = File.join(@directory, "example-link.xcconfig")
    File.symlink(path, link)
    lane = FixtureLane.new(artifact("VoxPocket.pkg"))
    assert_raises(FastlaneCore::Interface::FastlaneError) do
      lane.run(:mac, telemetry_path: link, runner_temp: File.realpath(@directory))
    end
    assert File.file?(path)
    assert_nil lane.build_options
    Dir.mktmpdir("example-other-runner-") do |other|
      assert_raises(FastlaneCore::Interface::FastlaneError) do
        lane.run(:mac, telemetry_path: path, runner_temp: File.realpath(other))
      end
    end
    assert File.file?(path)
    assert_nil lane.upload_options
  end
end
