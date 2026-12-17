# frozen_string_literal: true

require 'json'

module Lich
  module Gemstone
    # Spell-specific observations from the plain SPELL listing.
    module SpellStatus
      DAILY_SPELLS = {
        'Miracle'      => 350,
        'Time Stop'    => 550,
        'Regeneration' => 1150,
        'Divine Word'  => 1640,
      }.freeze

      CONDEMN = /^You have stored enough holy magic for (?<charges>\d+) out of (?<max_charges>\d+) empowered casts of Condemn, with (?<progress>\d+)\/(?<progress_needed>\d+) toward your next charge\.$/
      DAILY = /^You have cast the (?<name>#{Regexp.union(DAILY_SPELLS.keys)}) spell (?<uses_today>\d+) out of (?<max_uses>\d+) times for today\.$/
      SANCTIFY = /^Over your lifetime, you have spent (?<devotion_used>[\d,]+) of your devotion and bestowed Holy Fire upon (?<armaments_bestowed>\d+) armaments with Sanctify\.$/

      # @param spell_number [Integer] 309, 330, 350, 550, 1150, or 1640
      # @return [Hash, nil] Last reported values, or nil until seen. Daily
      #   counts are observations and may predate the current game day.
      #   Condemn reports :charges, :max_charges, :progress, and :progress_needed.
      #   Sanctify reports :devotion_used and :armaments_bestowed.
      #   Daily spells report :uses_today and :max_uses.
      def self.[](spell_number)
        stored = Infomon.get("spell_status.#{spell_number}")
        JSON.parse(stored, symbolize_names: true) if stored
      end

      # @api private
      def self.record(spell_number, fields)
        # Store the full report in one write so readers see consistent counts.
        Infomon.set("spell_status.#{spell_number}", JSON.generate(fields.transform_values { |value| value.delete(',').to_i }))
      end
    end
  end
end
