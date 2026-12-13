class Puppeteer::Tracing
  # @param client [Puppeteer::CDPSession]
  def initialize(client)
    @client = client
    @recording = false
  end

  def update_client(client)
    @client = client
  end

  DEFAULT_CATEGORIES = [
    '-*',
    'devtools.timeline',
    'v8.execute',
    'disabled-by-default-devtools.timeline',
    'disabled-by-default-devtools.timeline.frame',
    'toplevel',
    'blink.console',
    'blink.user_timing',
    'latencyInfo',
    'disabled-by-default-devtools.timeline.stack',
    'disabled-by-default-v8.cpu_profiler',
    'disabled-by-default-v8.cpu_profiler.hires',
  ].freeze

  def start(path: nil, screenshots: nil, categories: nil, buffer_size: nil)
    raise Puppeteer::Error.new('Cannot start recording trace while already recording trace.') if @recording
    option_categories = (categories || DEFAULT_CATEGORIES).dup

    if screenshots
      option_categories << 'disabled-by-default-devtools.screenshot'
    end

    ex_cat = option_categories.select { |cat| cat.start_with?('-') }.map { |cat| cat[1..-1] }
    in_cat = option_categories.reject { |cat| cat.start_with?('-') }
    @path = path
    @recording = true
    trace_config = {
      excludedCategories: ex_cat,
      includedCategories: in_cat,
    }
    trace_config[:traceBufferSizeInKb] = buffer_size unless buffer_size.nil?
    begin
      @client.send_message('Tracing.start',
        transferMode: 'ReturnAsStream',
        traceConfig: trace_config,
      )
    rescue
      @recording = false
      raise
    end
  end

  def stop
    client = @client
    promise = Async::Promise.new
    complete = client.add_event_listener('Tracing.tracingComplete') do |event|
      promise.resolve(event['stream']) unless promise.resolved?
    end
    disconnected = client.add_event_listener(CDPSessionEmittedEvents::Disconnected) do
      unless promise.resolved?
        promise.reject(Puppeteer::TargetCloseError.new(method: 'Tracing.end', error_message: 'Tracing failed: Target closed.'))
      end
    end
    begin
      client.send_message('Tracing.end')
      stream = promise.wait
    ensure
      @recording = false
      client.remove_event_listener(complete, disconnected)
    end
    chunks = Puppeteer::ProtocolStreamReader.new(client: client, handle: stream).read_as_chunks

    StringIO.open do |stringio|
      if @path
        file = Puppeteer::FileSystem.open_for_writing(@path, mode: 'wb')
        begin
          chunks.each do |chunk|
            file.write(chunk)
            stringio.write(chunk)
          end
        ensure
          file.close
        end
      else
        chunks.each do |chunk|
          stringio.write(chunk)
        end
      end

      stringio.string
    end
  ensure
    chunks&.close
  end
end
