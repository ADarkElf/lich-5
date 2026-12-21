# frozen_string_literal: true

require 'rspec'
require_relative '../support/child_ruby'

RSpec.describe ChildRuby do
  it 'returns what a successful child printed' do
    expect(described_class.capture('print "expected"')).to eq('expected')
  end

  it 'passes the script on standard input, quotes and shell characters untouched' do
    expect(described_class.capture(%q{print %q(a "b" 'c' $HOME %PATH% & | > `d`)})).to eq(%q(a "b" 'c' $HOME %PATH% & | > `d`))
  end

  it 'raises for a child that printed the expected text and then exited 9' do
    expect { described_class.capture('print "expected"; exit 9') }
      .to raise_error(described_class::Failed, /exit status 9.*stdout:\nexpected/m)
  end

  it 'includes what the failed child wrote to standard error' do
    expect { described_class.capture('warn "the reason"; exit 3') }
      .to raise_error(described_class::Failed, /exit status 3\nstderr:\nthe reason/)
  end

  it 'raises for a child that dies of an uncaught exception, with its message' do
    expect { described_class.capture('raise ArgumentError, "bad input"') }
      .to raise_error(described_class::Failed, /exit status 1.*bad input \(ArgumentError\)/m)
  end

  it 'does not mix standard error into the output of a successful child' do
    expect(described_class.capture('warn "noise"; print "expected"')).to eq('expected')
  end
end
