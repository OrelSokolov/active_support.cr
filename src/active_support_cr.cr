require "./core_ext"
require "attr_reader_cr"
require "./inflector"
require "./duration"
require "./time_ext"
require "./date"
require "./time_formats"
require "./string_inquiry"
require "./number_helper"
require "./concern"
require "./current_attributes"
require "./delegate"
require "./notifications"
require "./event_reporter"
require "./cache"
require "./i18n"
require "./message_verifier"
require "./marshal_string"
require "./message_encryptor"
require "./key_generator"
require "./process_shared"
require "./secure_random"

module ActiveSupport
  VERSION = "0.1.0"

  # The application's structured event reporter (`Rails.event` in
  # Rails 8.1; railties_cr exposes it as `CRails.event`). Replaceable
  # for tests: `ActiveSupport.event_reporter = EventReporter.new`.
  @@event_reporter = EventReporter.new

  def self.event_reporter : EventReporter
    @@event_reporter
  end

  def self.event_reporter=(reporter : EventReporter) : EventReporter
    @@event_reporter = reporter
  end
end
