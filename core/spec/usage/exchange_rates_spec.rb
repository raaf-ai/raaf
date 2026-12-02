# frozen_string_literal: true

require "spec_helper"

RSpec.describe RAAF::Usage::ExchangeRates do
  after { described_class.reset! }

  it "starts with a euro rate and the day it was read" do
    expect(described_class.usd_per("EUR")).to eq(1.09)
    expect(described_class.as_of("EUR")).to eq(Date.new(2026, 11, 30))
  end

  it "converts through the dollar" do
    described_class.set("EUR", 1.25)
    described_class.set("GBP", 1.5)

    expect(described_class.convert(10, from: "EUR", to: "USD")).to eq(12.5)
    expect(described_class.convert(12.5, from: :usd, to: :eur)).to eq(10.0)
    expect(described_class.convert(15, from: "GBP", to: "EUR")).to eq(18.0)
    expect(described_class.convert(7, from: "EUR", to: "eur")).to eq(7.0)
  end

  describe "a rate that applies from a day" do
    before do
      described_class.set("EUR", 1.05, as_of: Date.new(2026, 6, 1))
      described_class.set("EUR", 1.20, as_of: Date.new(2026, 9, 1))
    end

    it "gives the rate that was in force on the day asked for" do
      expect(described_class.usd_per("EUR", at: Date.new(2026, 7, 15))).to eq(1.05)
      expect(described_class.usd_per("EUR", at: Date.new(2026, 9, 1))).to eq(1.20)
      expect(described_class.usd_per("EUR", at: Date.new(2026, 12, 1))).to eq(1.09)
    end

    it "counts a time on its UTC day" do
      expect(described_class.usd_per("EUR", at: Time.utc(2026, 8, 31, 23, 59))).to eq(1.05)
      expect(described_class.usd_per("EUR", at: Time.new(2026, 9, 1, 1, 0, 0, "+02:00"))).to eq(1.05)
    end

    it "uses the earliest rate for a day before any rate" do
      expect(described_class.usd_per("EUR", at: Date.new(2020, 1, 1))).to eq(1.05)
    end

    it "does not use a rate before its day has come" do
      allow(Time).to receive(:now).and_return(Time.utc(2026, 12, 2, 12))
      described_class.set("EUR", 2.0, as_of: Date.new(2027, 1, 1))

      expect(described_class.usd_per("EUR")).to eq(1.09)
      expect(described_class.usd_per("EUR", at: Date.new(2027, 1, 2))).to eq(2.0)
    end

    it "says from which day the rate in force applies" do
      expect(described_class.as_of("EUR", at: Date.new(2026, 10, 1))).to eq(Date.new(2026, 9, 1))
    end

    it "converts at the rate of the day" do
      expect(described_class.convert(10, from: "EUR", to: "USD", at: Date.new(2026, 7, 1))).to eq(10.5)
      expect(described_class.convert(10, from: "EUR", to: "USD", at: Date.new(2026, 10, 1))).to eq(12.0)
    end

    it "replaces the rate of a day that is set again" do
      described_class.set("EUR", 1.06, as_of: Date.new(2026, 6, 1))

      expect(described_class.usd_per("EUR", at: Date.new(2026, 7, 15))).to eq(1.06)
    end

    it "lists the rates of a currency, oldest first" do
      expect(described_class.rates("EUR")).to eq(
        [{ as_of: Date.new(2026, 6, 1), usd_per_unit: 1.05 }, { as_of: Date.new(2026, 9, 1), usd_per_unit: 1.20 },
         { as_of: Date.new(2026, 11, 30), usd_per_unit: 1.09 }]
      )
    end

    it "makes a rate set without a day the only one, as it always was" do
      described_class.set("EUR", 1.25)

      expect(described_class.usd_per("EUR", at: Date.new(2026, 7, 15))).to eq(1.25)
      expect(described_class.as_of("EUR")).to be_nil
    end
  end

  it "refuses a currency it has no rate for" do
    expect { described_class.usd_per("JPY") }.to raise_error(ArgumentError, /No exchange rate for JPY/)
  end

  it "refuses a rate that is not positive, and a rate for the dollar" do
    expect { described_class.set("EUR", 0) }.to raise_error(ArgumentError, /must be positive/)
    expect { described_class.set("USD", 1.1) }.to raise_error(ArgumentError, /dollar is the unit/)
  end
end
