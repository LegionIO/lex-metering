# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/metering/helpers/economics'

RSpec.describe Legion::Extensions::Metering::Helpers::Economics do
  let(:economics_instance) { Class.new { include Legion::Extensions::Metering::Helpers::Economics }.new }
  let(:database) { Sequel.sqlite }

  before do
    database.create_table(:metering_records) do
      String :worker_id
      Integer :task_id
      Integer :input_tokens
      Integer :output_tokens
      Integer :latency_ms
      DateTime :recorded_at
    end
    database.create_table(:synapses) do
      primary_key :id
      Float :confidence
      String :status
    end
    database.create_table(:synapse_signals) do
      Integer :synapse_id
      Integer :task_id
    end
    database[:metering_records].multi_insert([
                                               { worker_id: 'worker-a', task_id: 11, input_tokens: 100, output_tokens: 50, latency_ms: 100,
recorded_at: Time.now },
                                               { worker_id: 'worker-a', task_id: 12, input_tokens: 200, output_tokens: 25, latency_ms: 300,
recorded_at: Time.now },
                                               { worker_id: 'worker-b', task_id: 21, input_tokens: 1000, output_tokens: 100, latency_ms: 500,
recorded_at: Time.now }
                                             ])
    database[:synapses].multi_insert([
                                       { id: 1, confidence: 0.9, status: 'active' },
                                       { id: 2, confidence: 0.4, status: 'observing' },
                                       { id: 3, confidence: 0.95, status: 'active' }
                                     ])
    database[:synapse_signals].multi_insert([
                                              { synapse_id: 1, task_id: 11 }, { synapse_id: 2, task_id: 12 }, { synapse_id: 3, task_id: 21 }
                                            ])
    allow(Legion::Data).to receive(:connection).and_return(database)
  end

  after { database.disconnect }

  describe '#payroll_summary' do
    it 'reports each worker using only its own linked synapses' do
      result = economics_instance.payroll_summary(period: :daily)

      expect(result[:workers]).to contain_exactly(
        include(worker_id: 'worker-a', task_count: 2, autonomy: :filter),
        include(worker_id: 'worker-b', task_count: 1, autonomy: :autonomous)
      )
      expect(result[:avg_productivity]).to eq(1.5)
    end
  end

  describe '#worker_report' do
    it 'reports the least autonomous evaluable synapse without losing cost metrics' do
      result = economics_instance.worker_report(worker_id: 'worker-a')

      expect(result).to include(productivity: 2, avg_latency: 200.0, autonomy_level: :filter)
      expect(result[:salary]).to be_within(0.000000001).of(0.001125)
    end

    [[0.0, :observe], [0.3, :filter], [0.6, :transform], [0.8, :autonomous], [1.0, :autonomous]].each do |confidence, mode|
      it "reports #{mode} at the synapse policy boundary #{confidence}" do
        database[:synapses].where(id: [1, 2]).update(confidence: confidence)

        expect(economics_instance.worker_report(worker_id: 'worker-a')[:autonomy_level]).to eq(mode)
      end
    end

    it 'reflects current confidence changes across retained task associations, not the cost period' do
      database[:metering_records].where(task_id: 12).update(recorded_at: Time.now - (2 * 86_400))
      database[:synapses].where(id: 2).update(confidence: 0.2)

      result = economics_instance.worker_report(worker_id: 'worker-a', period: :daily)
      expect(result).to include(productivity: 1, autonomy_level: :observe)

      database[:synapses].where(id: 2).update(confidence: 0.7)
      expect(economics_instance.worker_report(worker_id: 'worker-a')[:autonomy_level]).to eq(:transform)
    end

    it 'excludes dampened synapses and reports unknown when no evaluable synapses remain' do
      database[:synapses].where(id: 2).update(status: 'dampened')
      expect(economics_instance.worker_report(worker_id: 'worker-a')[:autonomy_level]).to eq(:autonomous)

      database[:synapses].where(id: 1).update(status: 'dampened')
      expect(economics_instance.worker_report(worker_id: 'worker-a')[:autonomy_level]).to eq(:unknown)
    end

    it 'does not assign another worker autonomy when task correlation is absent' do
      database[:metering_records].where(worker_id: 'worker-a').update(task_id: nil)

      expect(economics_instance.worker_report(worker_id: 'worker-a')[:autonomy_level]).to eq(:unknown)
      expect(economics_instance.worker_report(worker_id: 'unseen-worker')[:autonomy_level]).to eq(:unknown)
      expect(economics_instance.worker_report(worker_id: nil)[:autonomy_level]).to eq(:unknown)
    end

    it 'retains worker metrics when the optional synapse policy is not loaded' do
      hide_const('Legion::Extensions::Synapse::Helpers::Confidence')

      expect(economics_instance.worker_report(worker_id: 'worker-a')).to include(productivity: 2, autonomy_level: :unknown)
    end

    it 'retains worker metrics when optional synapse tables are absent' do
      database.drop_table(:synapse_signals)

      expect(economics_instance.worker_report(worker_id: 'worker-a')).to include(productivity: 2, autonomy_level: :unknown)
    end

    it 'handles a synapse database failure without discarding worker metrics' do
      allow(database).to receive(:[]).and_call_original
      allow(database).to receive(:[]).with(:synapses).and_raise(Sequel::DatabaseError, 'unavailable')
      expect(economics_instance).to receive(:handle_exception).with(
        instance_of(Sequel::DatabaseError), level: :warn, operation: :synapse_autonomy
      )

      expect(economics_instance.worker_report(worker_id: 'worker-a')).to include(productivity: 2, autonomy_level: :unknown)
    end
  end

  describe '#budget_forecast' do
    it 'projects the measured daily token cost over the requested days' do
      result = economics_instance.budget_forecast(days: 30)

      expect(result[:projected_cost]).to be_within(0.000000001).of(0.13275)
      expect(result[:trend]).to eq(:active)
    end
  end
end
