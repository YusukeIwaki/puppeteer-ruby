# rbs_inline: enabled

class Puppeteer::ConsoleMessage
  class Location
    def initialize(url:, line_number:, column_number: nil, script_id: nil)
      @script_id = script_id
      @url = url
      @line_number = line_number
      @column_number = column_number
    end

    attr_reader :script_id, :url, :line_number, :column_number
  end

  # @param log_type [String]
  # @param text [String]
  # @param args [Array<Puppeteer::JSHandle>]
  # @param stack_trace_locations [Array<Location>]
  def initialize(log_type, text, args, stack_trace_locations, page: nil, frame: nil, worker: nil)
    @page = page
    @frame = frame
    @worker = worker
    @log_type = log_type
    @text = text
    @args = args
    @stack_trace_locations =
      case stack_trace_locations
      when nil
        []
      when Array
        stack_trace_locations
      else
        [stack_trace_locations]
      end
  end

  attr_reader :page, :frame, :worker, :log_type, :text, :args

  # @return [Location]
  def location
    @stack_trace_locations.first
  end

  # @return [Array<Location>]
  def stack_trace
    @stack_trace_locations
  end
end
