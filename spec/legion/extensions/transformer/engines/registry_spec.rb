# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/transformer/engines/registry'

RSpec.describe Legion::Extensions::Transformer::Engines::Registry do
  it 'retains positional lookup, detection and rendering alongside keyword calls' do
    expect(described_class.fetch('static').render('{}', {}, template: 'shadow', payload: { changed: true })).to eq('{}')
    expect(described_class.detect('{}')).to equal(described_class.fetch(name: :static))
    expect(described_class.detect('<%= value %>').render('<%= value %>', { value: 4 }, template: 'shadow', payload: { value: 9 })).to eq('4')
    expect(described_class.fetch(:liquid).render('{{ name }}', { name: 'Ada' })).to eq('Ada')
    expect(described_class.fetch(:jsonpath).render('name', { name: 'Ada' })).to eq('Ada')
    expect { described_class.fetch(:missing) }.to raise_error(ArgumentError, /Unknown engine/)
    expect { Legion::Extensions::Transformer::Engines::Base.new.render('missing payload') }.to raise_error(ArgumentError)
    expect { Legion::Extensions::Transformer::Engines::Base.new.render('template', {}) }.to raise_error(NotImplementedError)
    expect { Legion::Extensions::Transformer::Engines::Base.new.render(template: 'template', payload: {}) }.to raise_error(NotImplementedError)
  end

  it 'resets registrations without changing the configured engine grants' do
    local = Class.new(described_class)
    local.register(Legion::Extensions::Transformer::Engines::Static)
    expect(local.fetch('static').name).to eq(:static)
    local.reset!
    expect { local.fetch(:static) }.to raise_error(ArgumentError, /Unknown engine/)
    local.register(engine_class: Legion::Extensions::Transformer::Engines::Static)
    expect(local.fetch(name: :static).name).to eq(:static)
    with_lookup = Class.new do
      define_method(:name) { local.fetch(:static).name }
    end
    expect(local.register(with_lookup)).to be_a(with_lookup)
  end

  it 'rejects trusted engine settings that are not an Array' do
    Legion::Settings.with_overlay(extensions: { transformer: { trusted_engines: 'erb' } }) do
      expect { described_class.fetch(:static) }
        .to raise_error(Legion::Extensions::Transformer::InvalidTransformation, /trusted_engines must be an Array/)
    end
  end

  it 'rejects template marker settings that are not an Array' do
    Legion::Settings.with_overlay(extensions: { transformer: { template_markers: '<%>' } }) do
      expect { described_class.detect('<%= value %>') }
        .to raise_error(Legion::Extensions::Transformer::InvalidTransformation, /template_markers must be an Array/)
    end
  end

  context 'with externally implemented engines' do
    let(:client) { Legion::Extensions::Transformer::Client.new }

    before do
      stub_const('Legion::Extensions::Transformer::Engines::Registry', Class.new(described_class))
    end

    around do |example|
      Legion::Settings.with_overlay(extensions: { transformer: { allowed_engines: { custom: true } } }) { example.run }
    end

    it 'calls a positional engine once with the original payload and options' do
      engine = Class.new do
        def name = :custom

        def render(template, payload, **opts)
          { value: "#{template} #{payload[:name]}#{opts[:suffix]}" }
        end
      end
      Legion::Extensions::Transformer::Engines::Registry.register(engine)
      result = client.transform(engine: 'custom', transformation: 'Hello', payload: { name: 'Ada' }, engine_options: { suffix: '!' })
      expect(result).to include(success: true, result: { value: 'Hello Ada!' })
    end

    it 'keeps keyword-only overrides callable and never retries an ArgumentError with another signature' do
      engine = Class.new do
        attr_reader :calls

        def name = :custom

        def render(template:, payload:, **)
          @calls = @calls.to_i + 1
          raise ArgumentError, "#{template} #{payload[:name]}"
        end
      end
      instance = Legion::Extensions::Transformer::Engines::Registry.register(engine_class: engine)
      expect { client.transform(engine: :custom, transformation: 'Failed', payload: { name: 'once' }) }.to raise_error(ArgumentError, 'Failed once')
      expect(instance.calls).to eq(1)
    end

    it 'lets a missing method in a custom engine escape the entire chain' do
      engine = Class.new do
        def name = :custom

        def render(_template, _payload, **)
          raise NoMethodError, 'missing implementation'
        end
      end
      Legion::Extensions::Transformer::Engines::Registry.register(engine)
      steps = [{ transformation: 'Run', engine: :custom }]
      expect { client.transform_chain(steps: steps, payload: {}) }.to raise_error(NoMethodError, /missing implementation/)
    end

    it 'propagates a legacy engine failure before checking output schema or calling another engine' do
      engine = Class.new do
        def name = :custom

        def render(_template, _payload, **)
          { success: false, reason: 'unavailable', message: 'no source' }
        end
      end
      Legion::Extensions::Transformer::Engines::Registry.register(engine)
      steps = [{ transformation: 'Run', engine: :custom, schema: { required: ['key'] } }, { transformation: 'Next', engine: :unknown }]
      result = client.transform_chain(steps: steps, payload: {})
      expect(result).to include(success: false, status: 'transformer.failed', reason: 'unavailable', message: 'no source')
    end
  end
end
