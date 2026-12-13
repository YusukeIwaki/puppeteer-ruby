class Puppeteer::Page
  class ScreenshotTaskQueue
    def initialize
      @semaphore = Async::Semaphore.new(1)
    end

    def acquire
      @semaphore.acquire
      Puppeteer::BrowserContext::ScreenshotGuard.new(@semaphore)
    end

    def wait
      acquire if @semaphore.blocking?
    end
  end
end
