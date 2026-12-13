require 'spec_helper'

RSpec.describe 'Tab targets' do
  it 'should report the tab target as the parent of the page target' do
    with_test_state do |page:, browser:, context:, **|
      target = page.target
      tab = target.parent
      expect(tab.type).to eq('tab')
      expect(tab.parent).to be_nil
      expect(tab.subtype).to be_nil
      expect(target.subtype).to be_nil
      expect(browser.targets).to include(tab)
      expect(context.targets).to include(tab)
    end
  end

  it 'should return the same page for the tab target and its page target' do
    with_test_state do |page:, context:, **|
      tab = page.target.parent
      expect(tab.page).to eq(page)
      expect(tab.as_page).to eq(page)
      expect(context.pages).to eq([page])
    end
  end

  it 'should emit target events for the tab target and its page target' do
    with_test_state do |context:, **|
      created = []
      destroyed = []
      context.on('targetcreated') { |target| created << target }
      context.on('targetdestroyed') { |target| destroyed << target }
      page = context.new_page
      target = page.target
      tab = target.parent
      expect(created).to include(tab, target)
      page.close
      expect(destroyed).to include(target, tab)
    end
  end
end
