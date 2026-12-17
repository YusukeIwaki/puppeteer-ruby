require 'spec_helper'
require 'timeout'
require 'weakref'

RSpec.describe Puppeteer::ReactorRunner do
  describe '#close' do
    it 'allows a closed runner to be garbage collected' do
      # Let the creating thread exit so its stack cannot keep the runner alive during GC.
      ref = Thread.new { WeakRef.new(described_class.new.tap(&:close)) }.value
      GC.start
      expect { ref.__getobj__ }.to raise_error(WeakRef::RefError)
    end
  end

  describe '#sync' do
    it 'propagates Async::Stop without hanging' do
      runner = described_class.new
      begin
        expect do
          Timeout.timeout(1.0) do
            runner.sync { raise Async::Stop.new('stopped') }
          end
        end.to raise_error(Async::Stop, 'stopped')
      ensure
        runner.close
      end
    end
  end
end
