# frozen_string_literal: true

require "date"

module RAAF

  module Usage

    # The rates costs are converted at
    #
    # RAAF counts costs in dollars, because most model vendors price in
    # dollars. A host that bills in another currency (Hetzner bills in euros)
    # keeps its list price in that currency in CostCalculator::PRICING, and the
    # price is converted here when a cost is asked for in dollars.
    #
    # The rates are fixed accounting rates, not live quotes: a cost page has to
    # give the same answer for the same usage tomorrow. For the same reason a
    # rate applies from a day on and never backwards. The application sets the
    # rate at boot and, when it refreshes it, adds the new one beside the old:
    #
    #   RAAF::Usage::ExchangeRates.set("EUR", 1.09, as_of: Date.new(2026, 11, 30))
    #   RAAF::Usage::ExchangeRates.set("EUR", 1.12, as_of: Date.new(2027, 3, 1))
    #
    #   RAAF::Usage::ExchangeRates.usd_per("EUR", at: Date.new(2027, 1, 10)) # => 1.09
    #   RAAF::Usage::ExchangeRates.usd_per("EUR", at: Date.new(2027, 3, 2))  # => 1.12
    #
    # Usage of January keeps its January cost after the rate of March is
    # added. Replacing the line instead of adding one re-costs everything that
    # came before at the new rate.
    #
    # A rate is the number of dollars one unit of the currency buys.
    module ExchangeRates

      # ECB reference rate of 2026-11-30, rounded.
      DEFAULTS = { "USD" => 1.0, "EUR" => 1.09 }.freeze
      DEFAULTS_AS_OF = Date.new(2026, 11, 30)

      # One rate and the day it applies from. +as_of+ is nil for a rate that
      # was set without a day, which then is the only rate of its currency.
      Rate = Struct.new(:as_of, :usd_per_unit)
      private_constant :Rate

      @mutex = Mutex.new

      class << self

        # Set a rate for a currency.
        #
        # With +as_of+ the rate applies from that day on, until the day of
        # the next rate, and the rates before it stay what they were. Without
        # it the rate replaces every rate of the currency and applies to all
        # days.
        #
        # @param currency [String, Symbol] ISO code, for example "EUR"
        # @param usd_per_unit [Numeric] Dollars one unit buys
        # @param as_of [Date, Time, nil] The first day the rate applies
        # @raise [ArgumentError] for a rate that is not positive, or for USD
        def set(currency, usd_per_unit, as_of: nil)
          code = normalize(currency)
          raise ArgumentError, "The dollar is the unit; its rate is 1" if code == "USD"
          raise ArgumentError, "A rate must be positive, got #{usd_per_unit.inspect}" unless usd_per_unit.to_f.positive?

          rate = Rate.new(as_of && day_of(as_of), usd_per_unit.to_f)

          @mutex.synchronize do
            kept = rate.as_of ? (@rates[code] || []).reject { |known| known.as_of.nil? || known.as_of == rate.as_of } : []
            @rates[code] = (kept + [rate]).sort_by { |known| known.as_of || Date.new(0) }
          end
        end

        # @param currency [String, Symbol]
        # @param at [Date, Time, nil] The day the amount is of; today when nil.
        #   A Time counts on its UTC day.
        # @return [Float] Dollars one unit of the currency bought on that day
        # @raise [ArgumentError] for a currency no rate is set for
        def usd_per(currency, at: nil)
          rate_on(currency, at).usd_per_unit
        end

        # @param currency [String, Symbol]
        # @param at [Date, Time, nil] The day asked about; today when nil
        # @return [Date, nil] The day the rate in force on that day applies
        #   from; nil for the dollar and for a rate set without a day
        def as_of(currency, at: nil)
          normalize(currency) == "USD" ? nil : rate_on(currency, at).as_of
        end

        # Every rate of a currency, oldest first.
        #
        # @param currency [String, Symbol]
        # @return [Array<Hash>] +{ as_of:, usd_per_unit: }+ each
        def rates(currency)
          code = normalize(currency)
          @mutex.synchronize { (@rates[code] || []).map(&:to_h) }
        end

        # Convert an amount between two currencies.
        #
        # @param amount [Numeric]
        # @param from [String, Symbol]
        # @param to [String, Symbol]
        # @param at [Date, Time, nil] The day the amount is of; today when nil
        # @return [Float]
        def convert(amount, from:, to:, at: nil)
          return amount.to_f if normalize(from) == normalize(to)

          amount.to_f * usd_per(from, at: at) / usd_per(to, at: at)
        end

        # Back to the built-in rates.
        def reset!
          @mutex.synchronize do
            @rates = DEFAULTS.to_h do |code, rate|
              [code, [Rate.new(code == "USD" ? nil : DEFAULTS_AS_OF, rate)]]
            end
          end
        end

        private

        # The rate in force on a day: the latest that applies from that day
        # or an earlier one. A day before every rate gets the earliest rate,
        # because a cost at a rate that is a little off is of more use than an
        # exception in the middle of a cost page.
        def rate_on(currency, at)
          code = normalize(currency)
          known = @mutex.synchronize { @rates[code] }
          raise ArgumentError, "No exchange rate for #{code}; set one with RAAF::Usage::ExchangeRates.set" if known.nil? || known.empty?

          day = day_of(at || Time.now)
          known.reverse_each.find { |rate| rate.as_of.nil? || rate.as_of <= day } || known.first
        end

        def day_of(at)
          at.respond_to?(:getutc) ? at.getutc.to_date : at.to_date
        end

        def normalize(currency)
          currency.to_s.upcase
        end

      end

      reset!

    end

  end

end
