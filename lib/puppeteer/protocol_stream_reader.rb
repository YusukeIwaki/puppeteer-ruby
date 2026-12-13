class Puppeteer::ProtocolStreamReader
  def initialize(client:, handle:)
    @client = client
    @handle = handle
  end

  include Enumerable

  def read_as_chunks
    self
  end

  def each(&block)
    return enum_for(:each) unless block
    return if @closed

    begin
      io_read(&block)
    ensure
      close
    end
  end

  def close
    return if @closed

    @closed = true
    @client.send_message('IO.close', handle: @handle)
  end

  private def io_read(&block)
    eof = false
    until eof
      response = @client.send_message('IO.read', handle: @handle)
      eof = response['eof']
      data =
        if response['base64Encoded']
          Base64.decode64(response['data'])
        else
          response['data']
        end
      block.call(data)
    end
  end
end
