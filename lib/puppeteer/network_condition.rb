# rbs_inline: enabled

class Puppeteer::NetworkCondition
  # @param download [Number] Download speed (bytes/s)
  # @param upload [Number] Upload speed (bytes/s)
  # @param latency [Number] Latency (ms)
  # @rbs download: Numeric -- Bytes per second or -1
  # @rbs upload: Numeric -- Bytes per second or -1
  # @rbs latency: Numeric -- Latency in milliseconds
  # @rbs offline: bool -- Whether the browser is offline
  # @rbs return: void -- Configure emulation
  def initialize(download: -1, upload: -1, latency: 0, offline: false)
    @offline = offline
    @download = download
    @upload = upload
    @latency = latency
  end

  attr_reader :offline, :download, :upload, :latency
end
