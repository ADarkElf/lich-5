# frozen_string_literal: true

module Lich
  module Gemstone
    # Last observed weapon enhancements, scoped to an item's server exist id.
    module WeaponImbues
      ITEM = /<a exist="(\d+)" noun="[^"]+">[^<]+<\/a>/
      EDGE = /^A bright glow forms around (?:your|the) #{ITEM} for a moment, then seems to seep into the weapon, giving it an inner glow\.\r?$/
      EDGE_END = /^Your #{ITEM} stops glowing\.\r?$/
      BLADE_CAST = /^A bolt of energy leaps from your hand to the #{ITEM} which seems to absorb the energy\. +After a few moments the #{ITEM} begins to shine with a brilliant luminescence\.\r?$/
      BLADE = /^The scintillating (?:red |blue |white |brown |silver )?light surrounding the #{ITEM} fades (some|away)\.\r?$/

      @edge = {}
      @blade = {}
      class << self
        # @param spell [Integer] 902 or 411
        # @param item [GameObj, String, Integer] item or server exist id
        # @return [Boolean, nil] active, expired, or unknown this session
        def imbued?(spell, item)
          id = item.respond_to?(:id) ? item.id.to_s : item.to_s
          case spell
          when 902 then @edge[id]
          when 411 then @blade[id]
          end
        end

        # @api private
        def observe(xml)
          return unless xml.include?('glow') || xml.include?('scintillating') || xml.include?('brilliant luminescence')

          xml.each_line do |line|
            case line
            when EDGE then @edge[Regexp.last_match(1)] = true
            when EDGE_END
              id = Regexp.last_match(1)
              @edge[id] = false if @edge[id]
            when BLADE_CAST
              target, shining_item = Regexp.last_match.captures
              @blade[target] = true if target == shining_item
            when BLADE then @blade[Regexp.last_match(1)] = Regexp.last_match(2) == 'some'
            end
          end
        end
      end
    end
  end
end
