#!/usr/bin/env ruby
# frozen_string_literal: true

require "cocoapods-core"

ROOT = File.expand_path("..", __dir__)
PODSPEC_PATH = File.join(ROOT, "KioskHost.podspec")

abort("Missing KioskHost.podspec at #{PODSPEC_PATH}") unless File.exist?(PODSPEC_PATH)

spec = Pod::Specification.from_file(PODSPEC_PATH)

def fail_check(msg)
  warn "FAIL: #{msg}"
  exit 1
end

fail_check("Expected spec name 'KioskHost', got #{spec.name.inspect}") unless spec.name == "KioskHost"
fail_check("Invalid semver version: #{spec.version.inspect}") unless spec.version.to_s =~ /\A\d+\.\d+\.\d+/

ios_target = spec.deployment_target(:ios)
fail_check("Missing iOS deployment target") if ios_target.nil? || ios_target.empty?
fail_check("iOS deployment target #{ios_target} must be >= 16.0") unless Gem::Version.new(ios_target) >= Gem::Version.new("16.0")

swift_versions = spec.swift_versions
fail_check("Missing swift_version declaration") if swift_versions.nil? || swift_versions.empty?

source_globs = Array(spec.attributes_hash["source_files"])
fail_check("source_files must be non-empty") if source_globs.empty?

matched_sources = []
source_globs.each do |glob|
  files = Dir.glob(File.join(ROOT, glob))
  fail_check("source_files glob '#{glob}' matched 0 files") if files.empty?
  matched_sources.concat(files)
end

matched_sources.each do |file|
  rel = file.sub("#{ROOT}/", "")
  if rel.include?("ObjCStubHeaders") || rel.include?("E2ETier") || rel.start_with?("Tests/")
    fail_check("source_files must not match test/stub file: #{rel}")
  end
end

header_globs = Array(spec.attributes_hash["public_header_files"])
fail_check("public_header_files must be non-empty") if header_globs.empty?
matched_headers = []
header_globs.each do |glob|
  files = Dir.glob(File.join(ROOT, glob))
  fail_check("public_header_files glob '#{glob}' matched 0 files") if files.empty?
  matched_headers.concat(files)
end

resource_bundles = spec.attributes_hash["resource_bundles"] || {}
fail_check("resource_bundles must include PrivacyInfo.xcprivacy") if resource_bundles.empty?

privacy_found = false
resource_bundles.each do |bundle_name, globs|
  Array(globs).each do |glob|
    files = Dir.glob(File.join(ROOT, glob))
    fail_check("resource_bundles[#{bundle_name}] glob '#{glob}' matched 0 files") if files.empty?
    privacy_found = true if files.any? { |f| File.basename(f) == "PrivacyInfo.xcprivacy" }
  end
end
fail_check("PrivacyInfo.xcprivacy not matched in resource_bundles") unless privacy_found

deps = spec.dependencies.map(&:name)
fail_check("Podspec must declare React-Core dependency in standalone mode (found: #{deps.inspect})") unless deps.include?("React-Core")

# Verify React Native CocoaPods integration path where react_native_pods.rb defines a
# private top-level `def install_modules_dependencies(spec)` on Object.
mock_called = false
Object.send(:define_method, :install_modules_dependencies) do |pod_spec|
  mock_called = true
  pod_spec.dependency "React-Core"
  pod_spec.dependency "React-RCTFabric"
end
Object.send(:private, :install_modules_dependencies)

rn_spec = Pod::Specification.from_file(PODSPEC_PATH)
fail_check("Podspec failed to invoke private top-level install_modules_dependencies(s)") unless mock_called
rn_deps = rn_spec.dependencies.map(&:name)
fail_check("Mocked install_modules_dependencies did not attach React-RCTFabric (found: #{rn_deps.inspect})") unless rn_deps.include?("React-RCTFabric")

puts "PASS: KioskHost.podspec (#{spec.version}, iOS >= #{ios_target}, Swift #{swift_versions.map(&:to_s).join(',')})"
puts "  Matched #{matched_sources.uniq.size} source files, #{matched_headers.uniq.size} public headers, and PrivacyInfo.xcprivacy."
puts "  Verified both standalone fallback and private top-level install_modules_dependencies(s) hook."
