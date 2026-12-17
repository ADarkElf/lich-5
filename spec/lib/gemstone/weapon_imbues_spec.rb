# frozen_string_literal: true

require_relative '../../../lib/gemstone/weapon_imbues'

RSpec.describe Lich::Gemstone::WeaponImbues do
  let(:item) { '<a exist="10" noun="sword">iron sword</a>' }
  let(:other) { '<a exist="11" noun="sword">iron sword</a>' }

  it 'attributes a successful edge and its generic fade to the same item' do
    described_class.observe("Your #{other} stops glowing.\r\n")
    expect(described_class.imbued?(902, 11)).to be_nil
    described_class.observe("A bright glow forms around your #{item} for a moment, then seems to seep into the weapon, giving it an inner glow.\r\n")
    expect(described_class.imbued?(902, Struct.new(:id).new('10'))).to be(true)
    described_class.observe("Your #{item} stops glowing.\r\n")
    expect(described_class.imbued?(902, 10)).to be(false)
  end

  it 'distinguishes partial from final blade fades and ignores ambiguous descriptions' do
    described_class.observe('It is surrounded by a scintillating light.')
    expect(described_class.imbued?(411, 11)).to be_nil
    line = "The scintillating silver light surrounding the #{item} fades"
    described_class.observe("#{line} some.\r\n")
    expect(described_class.imbued?(411, 10)).to be(true)
    described_class.observe("#{line} away.\r\n")
    expect(described_class.imbued?(411, 10)).to be(false)
  end

  it 'records the blade cast for the linked target before its first swing' do
    knife = '<a exist="21" noun="knife">knife</a>'
    staff = '<a exist="22" noun="staff">staff</a>'
    described_class.observe("Your #{knife} resists your attempt to use it.\r\n")
    described_class.observe("A bolt of energy leaps from your hand to the #{staff} but is deflected.  The energy dissipates into the air.\r\n")
    described_class.observe("You gesture.\r\nYour spell misfires!\r\n")
    expect(described_class.imbued?(411, 21)).to be_nil
    expect(described_class.imbued?(411, 22)).to be_nil

    described_class.observe("A bolt of energy leaps from your hand to the #{knife} which seems to absorb the energy.  After a few moments the #{knife} begins to shine with a brilliant luminescence.\r\n")
    expect(described_class.imbued?(411, 21)).to be(true)
    expect(described_class.imbued?(411, 22)).to be_nil
  end
end
