require 'spec_helper'

RSpec.describe Puppeteer::Page do
  include Utils::AttachFrame

  it 'should click the button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click svg' do
    with_test_state do |page:, **|
      page.content = <<~SVG
      <svg height="100" width="100">
        <circle onclick="javascript:window.__CLICKED=42" cx="50" cy="50" r="40" stroke="black" stroke-width="3" fill="red" />
      </svg>
      SVG

      page.click('circle')
      expect(page.evaluate('() => globalThis.__CLICKED')).to eq(42)
    end
  end

  it 'should click the button if window.Node is removed' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.evaluate('() => delete window.Node')
      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  # https://github.com/puppeteer/puppeteer/issues/4281
  it 'should click on a span with an inline element inside' do
    with_test_state do |page:, **|
      page.content = <<~HTML
      <style>
      span::before {
        content: 'q';
      }
      </style>
      <span onclick='javascript:window.CLICKED=42'></span>
      HTML

      page.click('span')
      expect(page.evaluate('() => globalThis.CLICKED')).to eq(42)
    end
  end

  it 'should not throw UnhandledPromiseRejection when page closes' do
    with_test_state do |page:, **|
      new_page = page.browser.new_page
      close_promise = async_promise do
        new_page.close
      rescue StandardError
      end
      click_promise = async_promise do
        new_page.mouse.click(1, 2)
      rescue StandardError
      end

      await_promises(close_promise, click_promise)
    end
  end

  it 'should click the button after navigation' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.click('button')
      page.goto("#{server.prefix}/input/button.html")
      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click with disabled javascript' do
    with_test_state do |page:, server:, **|
      page.javascript_enabled = false
      page.goto("#{server.prefix}/wrappedlink.html")

      page.wait_for_navigation do
        page.click('a')
      end
      expect(page.url).to eq("#{server.prefix}/wrappedlink.html#clicked")
    end
  end

  it 'should scroll and click with disabled javascript' do
    with_test_state do |page:, server:, **|
      page.javascript_enabled = false
      page.goto("#{server.prefix}/wrappedlink.html")

      body = page.wait_for_selector('body')
      body.evaluate("(el) => { el.style.paddingTop = '3000px'; }")
      body.dispose

      page.wait_for_navigation do
        page.click('a')
      end
      expect(page.url).to eq("#{server.prefix}/wrappedlink.html#clicked")
    end
  end

  it 'should click when one of inline box children is outside of viewport' do
    with_test_state do |page:, **|
      page.content = <<~HTML
      <style>
      i {
        position: absolute;
        top: -1000px;
      }
      </style>
      <span onclick='javascript:window.CLICKED = 42;'><i>woof</i><b>doggo</b></span>
      HTML
      page.click('span')
      expect(page.evaluate('() => globalThis.CLICKED')).to eq(42)
    end
  end

  it 'should select the text by triple clicking' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/textarea.html")
      page.focus('textarea')
      text = "This is the text that we are going to try to select. Let's see how it goes."
      page.keyboard.type_text(text)
      page.evaluate(<<~JAVASCRIPT)
      () => {
        globalThis.clicks = [];
        window.addEventListener('click', event => {
          globalThis.clicks.push(event.detail);
        });
      }
      JAVASCRIPT

      page.click('textarea', count: 3)
      expect(page.evaluate('() => globalThis.clicks')).to eq([1, 2, 3])

      selected_text = page.evaluate(<<~JAVASCRIPT)
      () => {
        const textarea = document.querySelector('textarea');
        return textarea.value.substring(
          textarea.selectionStart,
          textarea.selectionEnd
        );
      }
      JAVASCRIPT
      expect(selected_text).to eq(text)
    end
  end

  it 'should click offscreen buttons' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/offscreenbuttons.html")
      messages = []
      page.on('console') do |message|
        messages << message.text if message.log_type == 'log'
      end
      11.times do |i|
        # We might've scrolled to click a button - reset to (0, 0).
        page.evaluate('() => window.scrollTo(0, 0)')
        page.click("#btn#{i}")
      end
      expect(messages).to eq([
        'button #0 clicked',
        'button #1 clicked',
        'button #2 clicked',
        'button #3 clicked',
        'button #4 clicked',
        'button #5 clicked',
        'button #6 clicked',
        'button #7 clicked',
        'button #8 clicked',
        'button #9 clicked',
        'button #10 clicked',
      ])
    end
  end

  it 'should click half-offscreen elements' do
    with_test_state do |page:, **|
      page.content = <<~HTML
        <!DOCTYPE html>
        <style>
          body {
            overflow: hidden;
          }
          #target {
            width: 200px;
            height: 200px;
            background: red;
            position: fixed;
            left: -150px;
            top: -150px;
          }
        </style>
        <div id="target" onclick="window.CLICKED=true;"></div>
      HTML

      page.click('#target')
      expect(page.evaluate('() => globalThis.CLICKED')).to eq(true)

      element = page.wait_for_selector('#target')
      bounding_box = element.bounding_box
      expect({
        x: bounding_box.x,
        y: bounding_box.y,
        width: bounding_box.width,
        height: bounding_box.height,
      }).to eq({
        x: -150,
        y: -150,
        width: 200,
        height: 200,
      })
      expect(element.clickable_point).to eq({ x: 25, y: 25 })
    end
  end

  it 'should click wrapped links' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/wrappedlink.html")
      page.click('a')
      expect(page.evaluate('() => globalThis.__clicked')).to eq(true)
    end
  end

  it 'should click on checkbox input and toggle' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/checkbox.html")
      expect(page.evaluate('() => globalThis.result.check')).to be_nil

      page.click('input#agree')
      expect(page.evaluate('() => globalThis.result.check')).to eq(true)
      expect(page.evaluate('() => globalThis.result.events')).to eq([
        'mouseover',
        'mouseenter',
        'mousemove',
        'mousedown',
        'mouseup',
        'click',
        'input',
        'change',
      ])

      page.click('input#agree')
      expect(page.evaluate('() => globalThis.result.check')).to eq(false)
    end
  end

  it 'should click on checkbox label and toggle' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/checkbox.html")
      expect(page.evaluate('() => globalThis.result.check')).to be_nil

      page.click('label[for="agree"]')
      expect(page.evaluate('() => globalThis.result.check')).to eq(true)
      expect(page.evaluate('() => globalThis.result.events')).to eq([
        'click',
        'input',
        'change',
      ])

      page.click('label[for="agree"]')
      expect(page.evaluate('() => globalThis.result.check')).to eq(false)
    end
  end

  it 'should fail to click a missing button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      expect { page.click('button.does-not-exist') }.to raise_error(/No node found for selector: button.does-not-exist/)
    end
  end

  # https://github.com/puppeteer/puppeteer/issues/161
  it 'should not hang with touch-enabled viewports' do
    with_test_state do |page:, **|
      page.viewport = Puppeteer::Devices.iPhone_6.viewport
      page.mouse.down
      page.mouse.move(100, 10)
      page.mouse.up
    end
  end

  it 'should scroll and click the button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-5')
      expect(page.evaluate("() => document.querySelector('#button-5').textContent")).to eq('clicked')
      page.click('#button-80')
      expect(page.evaluate("() => document.querySelector('#button-80').textContent")).to eq('clicked')
    end
  end

  it 'should scroll the element into view when a sticky element covers it' do
    with_test_state do |page:, **|
      page.viewport = Puppeteer::Viewport.new(width: 800, height: 400)
      page.set_content(<<~'HTML')
        <style>
          body {
            margin: 0;
            height: 3000px;
          }
          #sticky {
            position: sticky;
            top: 0;
            height: 100px;
          }
          #spacer {
            height: 430px;
          }
          #target {
            display: block;
            margin-left: 50px;
            width: 120px;
            height: 40px;
          }
        </style>
        <div id="sticky">sticky header</div>
        <div id="spacer"></div>
        <button id="target">target</button>
        <script>
          window.clicked = [];
          document.addEventListener(
            'click',
            event => {
              window.clicked.push(event.target.id);
            },
            true,
          );
        </script>
      HTML
      page.evaluate('() => window.scrollTo(0, 500)')
      expect(page.evaluate("() => document.querySelector('#target').getBoundingClientRect().top")).to eq(30)
      page.click('#target')
      expect(page.evaluate('() => globalThis.clicked')).to eq(['target'])
    end
  end

  it 'should not scroll when the element is not covered' do
    with_test_state do |page:, **|
      page.viewport = Puppeteer::Viewport.new(width: 800, height: 400)
      page.set_content(<<~'HTML')
        <style>
          body {
            margin: 0;
            height: 3000px;
          }
          #target {
            position: absolute;
            top: 300px;
            left: 50px;
            width: 120px;
            height: 40px;
          }
        </style>
        <button id="target">target</button>
      HTML
      page.click('#target')
      expect(page.evaluate('() => window.scrollY')).to eq(0)
    end
  end

  it 'should throw when the element is still covered after scrolling' do
    with_test_state do |page:, **|
      page.viewport = Puppeteer::Viewport.new(width: 800, height: 400)
      page.set_content(<<~'HTML')
        <style>
          body {
            margin: 0;
          }
          #overlay {
            position: fixed;
            inset: 0;
          }
          #target {
            position: absolute;
            top: 200px;
            left: 50px;
            width: 120px;
            height: 40px;
          }
        </style>
        <button id="target">target</button>
        <div id="overlay"></div>
        <script>
          window.clicked = [];
          document.addEventListener(
            'click',
            event => {
              window.clicked.push(event.target.id);
            },
            true,
          );
        </script>
      HTML
      expect { page.click('#target') }.to raise_error(Puppeteer::Error, 'Node is covered by <div#overlay> at the click point')
      expect(page.evaluate('() => globalThis.clicked')).to eq([])
    end
  end

  it 'should click a checkbox that is covered by an element in its label' do
    with_test_state do |page:, **|
      page.set_content(<<~'HTML')
        <style>
          label {
            position: relative;
            display: inline-block;
            width: 60px;
            height: 30px;
          }
          input {
            position: absolute;
            inset: 0;
            opacity: 0;
            margin: 0;
          }
          span {
            position: absolute;
            inset: 0;
          }
        </style>
        <label
          ><input
            id="checkbox"
            type="checkbox" /><span></span
        ></label>
      HTML
      page.click('#checkbox')
      expect(page.eval_on_selector('#checkbox', 'element => element.checked')).to eq(true)
    end
  end

  it 'should check the click point given by the offset' do
    with_test_state do |page:, **|
      page.viewport = Puppeteer::Viewport.new(width: 800, height: 400)
      page.set_content(<<~'HTML')
        <style>
          body {
            margin: 0;
            height: 3000px;
          }
          #target {
            position: absolute;
            top: 200px;
            left: 50px;
            width: 200px;
            height: 40px;
          }
          #overlay {
            position: absolute;
            top: 200px;
            left: 140px;
            width: 120px;
            height: 40px;
          }
        </style>
        <button id="target">target</button>
        <div id="overlay"></div>
        <script>
          window.clicked = [];
          document.addEventListener(
            'click',
            event => {
              window.clicked.push(event.target.id);
            },
            true,
          );
        </script>
      HTML
      handle = page.query_selector('#target')
      handle.click(offset: { x: 10, y: 10 })
      expect(page.evaluate('() => globalThis.clicked')).to eq(['target'])
      expect { handle.click }.to raise_error(Puppeteer::Error, 'Node is covered by <div#overlay> at the click point')
      handle.dispose
    end
  end

  it 'should click an element that has slotted content in a shadow root' do
    with_test_state do |page:, **|
      page.set_content(<<~'HTML')
        <div id="host"><span id="slotted">slotted</span></div>
        <script>
          const shadowRoot = document.querySelector('#host').attachShadow({
            mode: 'open',
          });
          shadowRoot.innerHTML = '<button id="inner"><slot></slot></button>';
          window.clicked = [];
          shadowRoot.querySelector('#inner').addEventListener('click', () => {
            window.clicked.push('inner');
          });
        </script>
      HTML
      handle = page.evaluate_handle(<<~'JS')
        () => {
          return document
            .querySelector('#host')
            .shadowRoot.querySelector('#inner');
        }
      JS
      handle.as_element.click
      expect(page.evaluate('() => globalThis.clicked')).to eq(['inner'])
      handle.dispose
    end
  end

  it 'should click a label that is covered by its control' do
    with_test_state do |page:, **|
      page.set_content(<<~'HTML')
        <style>
          label {
            position: absolute;
            top: 20px;
            left: 20px;
            width: 100px;
            height: 30px;
          }
          input {
            position: absolute;
            top: 20px;
            left: 20px;
            width: 100px;
            height: 30px;
            margin: 0;
            opacity: 0;
          }
        </style>
        <label for="checkbox">label</label>
        <input
          id="checkbox"
          type="checkbox"
        />
      HTML
      page.click('label')
      expect(page.eval_on_selector('#checkbox', 'element => element.checked')).to eq(true)
    end
  end

  it 'should click an element in an iframe that is clipped by the parent' do
    with_test_state do |page:, **|
      page.viewport = Puppeteer::Viewport.new(width: 400, height: 300)
      page.set_content(<<~'HTML')
        <style>
          body {
            margin: 0;
          }
          iframe {
            position: absolute;
            top: 0;
            left: 0;
            width: 700px;
            height: 200px;
            border: 0;
          }
        </style>
        <iframe
          srcdoc='<style>body{margin:0}button{position:absolute;left:300px;top:50px;width:350px;height:40px}</style><button id="target" onclick="window.clicked=true">target</button>'
        ></iframe>
      HTML
      frame = page.frames[1]
      frame.wait_for_selector('#target')
      frame.click('#target')
      expect(frame.evaluate('() => globalThis.clicked')).to eq(true)
    end
  end

  it 'should click an element that has slotted content in a closed shadow root' do
    with_test_state do |page:, **|
      page.set_content(<<~'HTML')
        <div id="host"><span id="slotted">slotted</span></div>
      HTML
      handle = page.evaluate_handle(<<~'JS')
        () => {
          const host = document.querySelector('#host');
          const shadowRoot = host.attachShadow({mode: 'closed'});
          shadowRoot.innerHTML = '<button id="inner"><slot></slot></button>';
          const button = shadowRoot.querySelector('#inner');
          globalThis.clicked = [];
          button.addEventListener('click', () => {
            globalThis.clicked.push('inner');
          });
          return button;
        }
      JS
      handle.as_element.click
      expect(page.evaluate('() => globalThis.clicked')).to eq(['inner'])
      handle.dispose
    end
  end

  it 'should click an element in a label that is covered by the control' do
    with_test_state do |page:, **|
      page.set_content(<<~'HTML')
        <style>
          label {
            position: relative;
            display: block;
            width: 100px;
            height: 30px;
          }
          input {
            position: absolute;
            inset: 0;
            margin: 0;
            opacity: 0;
            z-index: 1;
          }
          #checkmark {
            position: absolute;
            inset: 0;
          }
        </style>
        <label>
          <input
            id="checkbox"
            type="checkbox"
          />
          <span id="checkmark"></span>
        </label>
      HTML
      page.click('#checkmark')
      expect(page.eval_on_selector('#checkbox', 'element => element.checked')).to eq(true)
    end
  end

  it 'should click a covered element when the covered check is turned off' do
    with_test_state do |page:, **|
      page.set_content(<<~'HTML')
        <style>
          #overlay {
            position: absolute;
            top: 0;
            left: 0;
            width: 100%;
            height: 100%;
          }
        </style>
        <button id="target">target</button>
        <div id="overlay"></div>
      HTML
      button = page.query_selector('#target')
      button.click(check_coverage: false)
      button.dispose
    end
  end

  it 'should double click the button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.evaluate(<<~JAVASCRIPT)
      () => {
        globalThis.double = false;
        const button = document.querySelector('button');
        button.addEventListener('dblclick', () => {
          globalThis.double = true;
        });
      }
      JAVASCRIPT

      button = page.query_selector('button')
      button.click(count: 2)
      expect(page.evaluate('() => globalThis.double')).to eq(true)
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should double multiple times' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.evaluate(<<~JAVASCRIPT)
      () => {
        globalThis.count = 0;
        const button = document.querySelector('button');
        button.addEventListener('dblclick', () => {
          globalThis.count++;
        });
      }
      JAVASCRIPT

      button = page.query_selector('button')
      button.click(count: 2)
      button.click(count: 2)
      expect(page.evaluate('() => globalThis.count')).to eq(2)
    end
  end

  it 'should click a partially obscured button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/button.html")
      page.evaluate(<<~JAVASCRIPT)
      () => {
        const button = document.querySelector('button');
        button.textContent = 'Some really long text that will go offscreen';
        button.style.position = 'absolute';
        button.style.left = '368px';
      }
      JAVASCRIPT

      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click a rotated button' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/rotatedButton.html")
      page.click('button')
      expect(page.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should fire contextmenu event on right click' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-8', button: 'right')
      expect(page.evaluate("() => document.querySelector('#button-8').textContent")).to eq('context menu')
    end
  end

  it 'should fire aux event on middle click' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-8', button: 'middle')
      expect(page.evaluate("() => document.querySelector('#button-8').textContent")).to eq('aux click')
    end
  end

  it 'should fire back click' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-8', button: 'back')
      expect(page.evaluate("() => document.querySelector('#button-8').textContent")).to eq('back click')
    end
  end

  it 'should fire forward click' do
    with_test_state do |page:, server:, **|
      page.goto("#{server.prefix}/input/scrollable.html")
      page.click('#button-8', button: 'forward')
      expect(page.evaluate("() => document.querySelector('#button-8').textContent")).to eq('forward click')
    end
  end

  # https://github.com/puppeteer/puppeteer/issues/206
  it 'should click links which cause navigation' do
    with_test_state do |page:, server:, **|
      page.content = "<a href=\"#{server.empty_page}\">empty.html</a>"
      page.click('a')
    end
  end

  it 'should click the button inside an iframe' do
    with_test_state do |page:, server:, **|
      page.goto(server.empty_page)
      page.content = '<div style="width:100px;height:100px">spacer</div>'
      attach_frame(page, 'button-test', "#{server.prefix}/input/button.html")

      frame = page.frames[1]
      button = frame.query_selector('button')
      button.click
      expect(frame.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  # https://github.com/puppeteer/puppeteer/issues/4110
  it 'should click the button with fixed position inside an iframe', enable_site_per_process_flag: true do
    with_test_state do |page:, server:, **|
      page.goto(server.empty_page)
      page.viewport = Puppeteer::Viewport.new(width: 500, height: 500)
      page.content = '<div style="width:100px;height:2000px">spacer</div>'
      attach_frame(page, 'button-test', "#{server.cross_process_prefix}/input/button.html")

      frame = page.frames[1]
      frame.eval_on_selector('button', "(button) => button.style.setProperty('position', 'fixed')")
      frame.click('button')
      expect(frame.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end

  it 'should click the button with deviceScaleFactor set' do
    with_test_state do |page:, server:, **|
      page.viewport = Puppeteer::Viewport.new(width: 400, height: 400, device_scale_factor: 5)
      expect(page.evaluate('() => window.devicePixelRatio')).to eq(5)
      page.content = '<div style="width:100px;height:100px">spacer</div>'
      attach_frame(page, 'button-test', "#{server.prefix}/input/button.html")

      frame = page.frames[1]
      button = frame.query_selector('button')
      button.click
      expect(frame.evaluate('() => globalThis.result')).to eq('Clicked')
    end
  end
end
