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
    # give the same answer for the same usage tomorrow. The application sets
    # them once at boot and refreshes them by hand:
    #
    #   RAAF::Usage::ExchangeRates.set("EUR", 1.09, as_of: Date.new(2026, 11, 30))
    #
    # A rate is the number of dollars one unit of the currency buys.
    module ExchangeRates

      # ECB reference rate of 2026-11-30, rounded.
      DEFAULTS = { "USD" => 1.0, "EUR" => 1.09 }.freeze
      DEFAULTS_AS_OF = Date.new(2026, 11, 30)

      @mutex = Mutex.new
      @rates = DEFAULTS.dup
      @as_of = { "EUR" => DEFAULTS_AS_OF }

      class << self

        # Set the rate for a currency.
        #
        # @param currency [String, Symbol] ISO code, for example "EUR"
        # @param usd_per_unit [Numeric] Dollars one unit buys
        # @param as_of [Date, nil] The day the rate was read
        # @raise [ArgumentError] for a rate that is not positive, or for USD
        def set(currency, usd_per_unit, as_of: nil)
          code = normalize(currency)
          raise ArgumentError, "The dollar is the unit; its rate is 1" if code == "USD"
          raise ArgumentError, "A rate must be positive, got #{usd_per_unit.inspect}" unless usd_per_unit.to_f.positive?

          @mutex.synchronize do
            @rates[code] = usd_per_unit.to_f
            @as_of[code] = as_of
          end
        end

        # @return [Float] Dollars one unit of the currency buys
        # @raise [ArgumentError] for a currency no rate is set for
        def usd_per(currency)
          code = normalize(currency)
          @mutex.synchronize { @rates[code] } ||
            raise(ArgumentError, "No exchange rate for #{code}; set one with RAAF::Usage::ExchangeRates.set")
        end

        # @return [Date, nil] The day the currency's rate was read
        def as_of(currency)
          @mutex.synchronize { @as_of[normalize(currency)] }
        end

        # Convert an amount between two currencies.
        #
        # @param amount [Numeric]
        # @param from [String, Symbol]
        # @param to [String, Symbol]
        # @return [Float]
        def convert(amount, from:, to:)
          return amount.to_f if normalize(from) == normalize(to)

          amount.to_f * usd_per(from) / usd_per(to)
        end

        # Back to the built-in rates.
        def reset!
          @mutex.synchronize do
            @rates = DEFAULTS.dup
            @as_of = { "EUR" => DEFAULTS_AS_OF }
          end
        end

        private

        def normalize(currency)
          currency.to_s.upcase
        end

      end

    end

  end

end
