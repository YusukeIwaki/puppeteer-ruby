# frozen_string_literal: true
# rbs_inline: enabled

class Puppeteer::RemoteException
  attr_reader :name, :text, :stack_trace, :location, :handle, :raw_exception_details

  # @rbs details: Hash[String, untyped] -- Runtime.exceptionThrown details
  # @rbs context: Puppeteer::ExecutionContext? -- Live execution context, when available
  # @rbs return: void -- Build the exception from Chrome's rendered diagnostic
  def initialize(details, context)
    @raw_exception_details = details
    exception = details['exception']
    if exception.nil?
      @name = 'Error'
      @text = details['text']
    elsif exception['subtype'] == 'error'
      @text = exception['description'].to_s.partition("\n    at ").first
      @name = @text.partition("\n").first.partition(': ').first
    else
      @name = ''
      @text = exception['description'] || exception['unserializableValue'] ||
        (exception.key?('value') ? JSON.generate(exception['value']) : 'undefined')
      @text = exception['value'] if exception['type'] == 'string'
    end
    @stack_trace = Array(details.dig('stackTrace', 'callFrames')).map do |frame|
      frame.slice('url', 'lineNumber', 'columnNumber', 'functionName')
    end
    @location = @stack_trace.first || details.slice('url', 'lineNumber', 'columnNumber')
    if exception && context
      @handle = Puppeteer::JSHandle.create(context: context, remote_object: Puppeteer::RemoteObject.new(exception))
    end
  end
end
