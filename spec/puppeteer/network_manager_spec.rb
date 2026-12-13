require 'spec_helper'

RSpec.describe Puppeteer::NetworkManager do
  let(:client) { double(Puppeteer::CDPSession).as_null_object }
  let(:frame_manager) { double(Puppeteer::FrameManager).as_null_object }
  let(:instance) { described_class.new(client, false, frame_manager) }

  describe 'extra_http_headers' do
    subject { instance.extra_http_headers = headers }

    context 'when setting non-string values' do
      let(:headers) { { 'My-Header' => ['Puppeteer', Puppeteer::VERSION] } }
      it { expect { subject }.to raise_error(ArgumentError) }
    end

    context 'when setting valid hash' do
      before do
        instance.extra_http_headers = { 'custom-key' => 'custom-value' }
      end

      let(:headers) { { 'My-Header' => 'Puppeteer 1' } }

      it 'updates extra_http_headers' do
        subject
        expect(instance.extra_http_headers).not_to have_key('custom-key')
        expect(instance.extra_http_headers['my-header']).to eq('Puppeteer 1')
      end
    end

    context 'Updating headers with getter and setter' do
      before do
        instance.extra_http_headers = { 'custom-key' => 'custom-value' }
      end

      let(:headers) { instance.extra_http_headers }

      context 'when new header contains non-string values' do
        before do
          headers['custom-key'] = ['Puppeteer', Puppeteer::VERSION]
        end

        it 'keeps original extra_http_headers' do
          expect { subject }.to raise_error(ArgumentError)
          expect(instance.extra_http_headers['custom-key']).to eq('custom-value')
        end
      end

      context 'with new header' do
        before do
          headers['New-custom-key'] = 'new-custom-value'
        end

        it 'updates extra_http_headers' do
          subject
          expect(instance.extra_http_headers['custom-key']).to eq('custom-value')
          expect(instance.extra_http_headers['new-custom-key']).to eq('new-custom-value')
        end
      end

      context 'with replacing key' do
        before do
          headers.delete('custom-key')
          headers['New-custom-key'] = 'new-custom-value'
        end

        it 'updates extra_http_headers' do
          subject
          expect(instance.extra_http_headers).not_to have_key('custom-key')
          expect(instance.extra_http_headers['new-custom-key']).to eq('new-custom-value')
        end
      end
    end

    context 'Trying to update with getter' do
      subject { instance.extra_http_headers[new_key] = new_value }

      before do
        instance.extra_http_headers = { 'custom-key' => 'custom-value' }
      end

      let(:new_key) { 'My-Header' }
      let(:new_value) { 'My-Value' }

      it "doesn't update extra_http_headers" do
        expect { subject }.not_to change { instance.extra_http_headers }
      end
    end
  end

  describe 'request interception' do
    it 'does not block when requestPaused arrives before requestWillBeSent' do
      allow(frame_manager).to receive(:frame).and_return(nil)
      allow(client).to receive(:send_message)
      instance.request_interception = true

      started = Async::Promise.new
      gate = Async::Promise.new
      finished = Async::Promise.new

      instance.add_event_listener(NetworkManagerEmittedEvents::Request) do |request|
        request.enqueue_intercept_action(lambda do
          started.resolve(true) unless started.resolved?
          gate.wait
          request.continue
          finished.resolve(true) unless finished.resolved?
        end)
      end

      network_request_id = 'request-1'
      fetch_request_id = 'fetch-1'
      request_url = 'http://example.test/one.png'

      request_paused_event = {
        'requestId' => fetch_request_id,
        'networkId' => network_request_id,
        'request' => {
          'url' => request_url,
          'method' => 'GET',
          'headers' => {},
        },
        'resourceType' => 'Image',
      }

      request_will_be_sent_event = {
        'requestId' => network_request_id,
        'loaderId' => network_request_id,
        'request' => {
          'url' => request_url,
          'method' => 'GET',
          'headers' => {},
        },
        'type' => 'Image',
        'initiator' => {},
      }

      instance.instance_variable_get(:@network_event_manager)
              .store_request_paused(network_request_id, request_paused_event)

      Async do
        Puppeteer::AsyncUtils.async_timeout(100, -> {
          instance.send(:handle_request_will_be_sent, request_will_be_sent_event, client)
        }).wait

        Puppeteer::AsyncUtils.async_timeout(1000, started).wait
        expect(finished.resolved?).to eq(false)

        gate.resolve(true)
        Puppeteer::AsyncUtils.async_timeout(1000, finished).wait
      end.wait
    end
  end

  it 'should not override the user agent when nothing is emulated' do
    commands = []
    allow(client).to receive(:send_message) do |method, *|
      commands << method
    end
    manager = described_class.new(client, false, frame_manager)

    manager.init
    expect(commands).not_to include('Network.setUserAgentOverride')

    manager.set_user_agent('custom-user-agent')
    expect(commands).to include('Network.setUserAgentOverride')
  end

  it 'should reset the override when the emulated accept-language is cleared' do
    commands = []
    allow(client).to receive(:send_message) do |method, *|
      commands << method
    end
    browser = double(Puppeteer::Browser, user_agent: 'browser-user-agent')
    page = double(Puppeteer::Page, browser: browser)
    allow(frame_manager).to receive(:page).and_return(page)
    manager = described_class.new(client, false, frame_manager)

    manager.init
    expect(commands).not_to include('Network.setUserAgentOverride')

    manager.set_accept_language('fr-FR')
    expect(commands.count('Network.setUserAgentOverride')).to eq(1)

    # Clearing the emulated accept-language must still send an override so the
    # browser is reset back to its defaults instead of keeping the stale value.
    manager.set_accept_language(nil)
    expect(commands.count('Network.setUserAgentOverride')).to eq(2)
  end

  describe 'client configuration' do
    it 'should not throw if page().browser().userAgent() throws' do
      browser = double(Puppeteer::Browser)
      page = double(Puppeteer::Page, browser: browser)
      manager_frame_manager = double(Puppeteer::FrameManager, page: page)
      manager = described_class.new(client, false, manager_frame_manager)
      error = Puppeteer::TargetCloseError.new(
        method: 'Browser.getVersion',
        error_message: 'Target closed',
      )
      allow(browser).to receive(:user_agent).and_raise(error)

      expect { manager.init }.not_to raise_error
    end
  end

  describe 'custom error logger' do
    it 'forwards auth protocol failures to the error logger' do
      errors = []
      logger = lambda do |prefix|
        if prefix == Puppeteer::DebugPrefixes::ERROR
          lambda { |error| errors << error }
        end
      end
      manager = described_class.new(client, false, frame_manager, logger: logger)
      manager.authenticate(username: 'user', password: 'pass')
      error = Puppeteer::Error.new('test auth protocol failure')
      allow(client).to receive(:send_message).and_raise(error)

      manager.send(:handle_auth_required, { 'requestId' => 'request-id' }, client)

      expect(errors).to include(error)
    end
  end

  describe 'restarted requests (crbug.com/1196004)' do
    let(:network_id) { '3C6E9E2A5D1B4F3F5E8C0B1A2D3E4F50' }
    let(:frame_id) { '84AC261A351B86932B775B76D1DD79F8' }
    let(:font) do
      { 'url' => 'https://example.com/fonts/font.woff2', 'method' => 'GET', 'headers' => {},
        'initialPriority' => 'VeryHigh', 'referrerPolicy' => 'strict-origin-when-cross-origin' }
    end
    let(:jobs) { %w[interception-job-1.0 interception-job-2.0] }
    let(:requests) { [] }
    let(:finished) { [] }
    let(:commands) { [] }
    let(:other_url) { 'https://example.com/fonts/other.woff2' }

    def session
      Object.new.extend(Puppeteer::EventCallbackable).tap do |cdp|
        allow(cdp).to receive(:send_message) do |method, params = nil|
          commands << [cdp, method, params]
        end
      end
    end

    let(:client) { session }

    def setup_interception(&handler)
      allow(frame_manager).to receive(:frame).and_return(nil)
      instance.request_interception = true
      instance.on(NetworkManagerEmittedEvents::Request) do |request|
        requests << request
        handler.call(request)
      end
      instance.on(NetworkManagerEmittedEvents::RequestFinished) { |request| finished << request }
    end

    def sent(method, cdp = client)
      commands.filter_map { |owner, name, params| params if owner == cdp && method == name }
    end

    def start_request(payload = font, redirect: nil)
      client.emit_event('Network.requestWillBeSent', {
        'requestId' => network_id, 'loaderId' => '11ACE9783588040D644B905E8B55285B',
        'documentURL' => 'https://example.com/', 'type' => 'Font', 'frameId' => frame_id,
        'request' => payload.merge('mixedContentType' => 'none', 'isSameSite' => true),
        'timestamp' => 224604.980827, 'wallTime' => 1637955746.786191,
        'initiator' => { 'type' => 'parser', 'url' => 'https://example.com/style.css' },
        'redirectHasExtraInfo' => false, 'redirectResponse' => redirect, 'hasUserGesture' => false
      })
    end

    def pause(index, payload: font, cdp: client, redirect: nil)
      cdp.emit_event('Fetch.requestPaused', {
        'requestId' => jobs[index], 'request' => payload, 'resourceType' => 'Font',
        'frameId' => frame_id, 'networkId' => network_id, 'redirectedRequestId' => redirect
      }.compact)
    end

    def finish_request
      client.emit_event('Network.responseReceived', {
        'requestId' => network_id, 'loaderId' => '11ACE9783588040D644B905E8B55285B',
        'timestamp' => 224605.0, 'type' => 'Font', 'hasExtraInfo' => false, 'frameId' => frame_id,
        'response' => {
          'url' => font['url'], 'status' => 200, 'statusText' => 'OK', 'headers' => {},
          'mimeType' => 'font/woff2', 'charset' => '', 'connectionReused' => false,
          'connectionId' => 1, 'encodedDataLength' => 100, 'securityState' => 'secure'
        }
      })
      client.emit_event('Network.loadingFinished', {
        'requestId' => network_id, 'timestamp' => 224605.1, 'encodedDataLength' => 100
      })
    end

    it 'should continue the restarted request with the same overrides' do
      setup_interception { |request| request.continue(headers: { 'x-test' => '1' }) }
      start_request
      pause(0)
      pause(1)
      finish_request
      expect(requests.size).to eq(1)
      expect(sent('Fetch.continueRequest')).to eq(jobs.map { |id| { requestId: id, headers: [{ name: 'x-test', value: '1' }] } })
      expect(finished.map(&:url)).to eq([font['url']])
    end

    it 'should detect the restart when the URL and method were overridden' do
      setup_interception { |request| request.continue(url: other_url, method: 'POST') }
      start_request
      pause(0)
      pause(1, payload: font.merge('url' => other_url, 'method' => 'POST'))
      finish_request
      expect(requests.size).to eq(1)
      expect(sent('Fetch.continueRequest')).to eq(jobs.map { |id| { requestId: id, url: other_url, method: 'POST' } })
      expect(finished.map(&:url)).to eq([font['url']])
    end

    it 'should not mistake a same-URL redirect for a restart' do
      setup_interception(&:continue)
      start_request
      pause(0)
      pause(1, redirect: jobs.first)
      start_request(redirect: {
        'url' => font['url'], 'status' => 307, 'statusText' => 'Temporary Redirect',
        'headers' => { 'location' => font['url'] }
      })
      finish_request
      expect(requests.size).to eq(2)
      expect(requests.last.redirect_chain).to eq([requests.first])
      expect(sent('Fetch.continueRequest')).to eq(jobs.map { |id| { requestId: id } })
      expect(finished.map(&:url)).to eq([font['url'], font['url']])
    end

    it 'should detect the restart when the URL has a fragment' do
      payload = font.merge('url' => 'https://example.com/fonts/font.eot?', 'urlFragment' => '#iefix')
      setup_interception(&:continue)
      start_request(payload)
      pause(0, payload: payload)
      pause(1, payload: payload)
      finish_request
      expect(requests.size).to eq(1)
      expect(sent('Fetch.continueRequest')).to eq(jobs.map { |id| { requestId: id } })
      expect(finished.map(&:url)).to eq(['https://example.com/fonts/font.eot?#iefix'])
    end

    it 'should detect the restart when it pauses the original URL despite an override' do
      setup_interception { |request| request.continue(url: other_url) }
      start_request
      pause(0)
      pause(1)
      expect(requests.size).to eq(1)
      expect(sent('Fetch.continueRequest')).to eq(jobs.map { |id| { requestId: id, url: other_url } })
    end

    it 'should respond to the restarted request when the user responded' do
      setup_interception { |request| request.respond(status: 200, body: 'font') }
      start_request
      pause(0)
      pause(1)
      expect(requests.size).to eq(1)
      expect(sent('Fetch.fulfillRequest').map { |params| params[:requestId] }).to eq(jobs)
      expect(sent('Fetch.continueRequest')).to be_empty
    end

    it 'should respond to the restarted request when the user responded cooperatively' do
      setup_interception { |request| request.respond(status: 200, body: 'font', priority: 0) }
      start_request
      pause(0)
      Async::Task.current.yield if Async::Task.current?
      pause(1)
      expect(requests.size).to eq(1)
      expect(sent('Fetch.fulfillRequest').map { |params| params[:requestId] }).to eq(jobs)
      expect(sent('Fetch.continueRequest')).to be_empty
    end

    it 'should abort the restarted request when the user aborted' do
      setup_interception { |request| request.abort(error_code: :blockedbyclient) }
      start_request
      pause(0)
      pause(1)
      expect(requests.size).to eq(1)
      expect(sent('Fetch.failRequest')).to eq(jobs.map { |id| { requestId: id, errorReason: 'BlockedByClient' } })
      expect(sent('Fetch.continueRequest')).to be_empty
    end

    it 'should replay the restarted request on the session that paused it again' do
      setup_interception { |request| request.abort(error_code: :blockedbyclient) }
      other = session
      instance.add_client(other)
      start_request
      pause(0)
      pause(1, cdp: other)
      expect(requests.size).to eq(1)
      expect(sent('Fetch.failRequest')).to eq([{ requestId: jobs.first, errorReason: 'BlockedByClient' }])
      expect(sent('Fetch.failRequest', other)).to eq([{ requestId: jobs.last, errorReason: 'BlockedByClient' }])
    end
  end
end
