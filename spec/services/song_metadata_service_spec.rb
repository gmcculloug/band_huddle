require 'spec_helper'

RSpec.describe SongMetadataService do
  # Minimal stand-in for the injected HTTP adapter: routes are matched by URL
  # substring, and a route value can be a [status, body] pair or a callable.
  class FakeHttp
    attr_reader :requests

    def initialize(routes)
      @routes = routes
      @requests = []
    end

    def get(url)
      @requests << url
      route = @routes.find { |fragment, _| url.include?(fragment) }
      raise Errno::ECONNREFUSED, url unless route

      value = route.last
      value.respond_to?(:call) ? value.call(url) : value
    end
  end

  let(:itunes_response) do
    [200, {
      resultCount: 1,
      results: [{
        wrapperType: 'track',
        kind: 'song',
        trackName: 'Billie Jean',
        artistName: 'Michael Jackson',
        collectionName: 'Thriller',
        releaseDate: '1982-11-29T08:00:00Z',
        primaryGenreName: 'Pop',
        trackTimeMillis: 293_802
      }]
    }.to_json]
  end

  let(:deezer_search_response) do
    [200, {
      data: [{
        id: 4603408,
        title: 'Billie Jean',
        duration: 293,
        artist: { name: 'Michael Jackson' }
      }]
    }.to_json]
  end

  let(:deezer_track_response) do
    [200, {
      id: 4603408,
      title: 'Billie Jean',
      bpm: 117.1,
      duration: 293,
      release_date: '1982-11-29',
      album: { title: 'Thriller', release_date: '1982-11-29' }
    }.to_json]
  end

  let(:routes) do
    {
      'itunes.apple.com' => itunes_response,
      'api.deezer.com/search' => deezer_search_response,
      'api.deezer.com/track' => deezer_track_response
    }
  end

  let(:http) { FakeHttp.new(routes) }

  before { described_class.clear_cache! }

  def search(title: 'Billie Jean', artist: 'Michael Jackson', adapter: http)
    described_class.new(title: title, artist: artist, http: adapter).search
  end

  describe '#search' do
    it 'merges tempo from Deezer with album, year and genre from iTunes' do
      candidate = search[:candidates].first

      expect(search[:failures]).to be_empty
      expect(candidate).to include(
        title: 'Billie Jean',
        artist: 'Michael Jackson',
        album: 'Thriller',
        year: 1982,
        genre: 'Pop',
        duration: '4:53',
        tempo: 117,
        key: nil
      )
      expect(candidate[:sources]).to contain_exactly('itunes', 'deezer')
    end

    it 'treats a zero Deezer bpm as unavailable' do
      routes['api.deezer.com/track'] = [200, { bpm: 0, duration: 293 }.to_json]

      expect(search[:candidates].first[:tempo]).to be_nil
    end

    it 'falls back to Deezer when iTunes fails' do
      routes['itunes.apple.com'] = ->(_url) { raise Timeout::Error }

      result = search

      expect(result[:failures]).to eq(['itunes'])
      expect(result[:candidates].first[:tempo]).to eq(117)
    end

    it 'reports both providers as failed when neither responds' do
      routes['itunes.apple.com'] = ->(_url) { raise Timeout::Error }
      routes['api.deezer.com/search'] = ->(_url) { raise Errno::ECONNRESET }

      result = search

      expect(result[:candidates]).to be_empty
      expect(result[:failures]).to contain_exactly('itunes', 'deezer')
    end

    it 'returns no candidates when the artist does not match' do
      result = search(artist: 'Wham!')

      expect(result[:candidates]).to be_empty
      expect(result[:failures]).to be_empty
    end

    it 'accepts a versioned title containing the searched title' do
      routes['api.deezer.com/search'] = [200, { data: [] }.to_json]
      routes['itunes.apple.com'] = [200, {
        results: [{
          wrapperType: 'track',
          kind: 'song',
          trackName: 'Billie Jean (Long Version)',
          artistName: 'Michael Jackson',
          collectionName: 'Thriller 40',
          releaseDate: '1982-11-30T08:00:00Z',
          primaryGenreName: 'Pop',
          trackTimeMillis: 380_000
        }]
      }.to_json]

      expect(search[:candidates].first[:duration]).to eq('6:20')
    end

    it 'matches titles case- and punctuation-insensitively' do
      expect(search(title: 'billie jean!')[:candidates]).not_to be_empty
    end

    it 'caps results at three candidates' do
      routes['api.deezer.com/search'] = [200, { data: [] }.to_json]
      routes['itunes.apple.com'] = [200, {
        results: ['', ' (Live)', ' (Remix)', ' (Demo)', ' (Acoustic)', ' (Radio Edit)'].map do |suffix|
          {
            wrapperType: 'track',
            kind: 'song',
            trackName: "Billie Jean#{suffix}",
            artistName: 'Michael Jackson',
            collectionName: "Album#{suffix}",
            releaseDate: '1982-11-29T08:00:00Z',
            primaryGenreName: 'Pop',
            trackTimeMillis: 293_000
          }
        end
      }.to_json]

      expect(search[:candidates].length).to eq(3)
    end

    it 'returns early for a blank title without calling any provider' do
      result = search(title: '  ')

      expect(result).to eq(candidates: [], failures: [])
      expect(http.requests).to be_empty
    end

    it 'does not cache a partial failure' do
      routes['itunes.apple.com'] = ->(_url) { raise Timeout::Error }

      first = search
      second = search

      expect(first[:failures]).to eq(['itunes'])
      expect(second[:failures]).to eq(['itunes'])
      expect(http.requests.count { |url| url.include?('api.deezer.com/search') }).to eq(2)
    end

    it 'serves repeat lookups from the cache' do
      search
      request_count = http.requests.length

      search

      expect(http.requests.length).to eq(request_count)
    end

    it 'ranks an exact artist match above a similar name' do
      routes.clear
      routes['itunes.apple.com'] = [200, { results: [] }.to_json]
      routes['api.deezer.com/search'] = [200, {
        data: [
          { id: 1, title: 'Dancing Queen', duration: 232, artist: { name: 'ABBA Revival Band' } },
          { id: 2, title: 'Dancing Queen', duration: 231, artist: { name: 'ABBA' } }
        ]
      }.to_json]
      routes['api.deezer.com/track/1'] = [200, { bpm: 201, duration: 232 }.to_json]
      routes['api.deezer.com/track/2'] = [200, { bpm: 100.8, duration: 231 }.to_json]

      candidates = search(title: 'Dancing Queen', artist: 'ABBA')[:candidates]

      expect(candidates.first[:artist]).to eq('ABBA')
      expect(candidates.first[:tempo]).to eq(101)
      expect(candidates.last[:artist]).to eq('ABBA Revival Band')
    end

    it 'prefers the lower tempo when releases disagree by a factor of two' do
      routes.clear
      routes['itunes.apple.com'] = [200, { results: [] }.to_json]
      routes['api.deezer.com/search'] = [200, {
        data: [
          { id: 1, title: 'Dancing Queen', duration: 231, artist: { name: 'ABBA' } },
          { id: 2, title: 'Dancing Queen', duration: 231, artist: { name: 'ABBA' } }
        ]
      }.to_json]
      routes['api.deezer.com/track/1'] = [200, { bpm: 201, duration: 231 }.to_json]
      routes['api.deezer.com/track/2'] = [200, { bpm: 100, duration: 231 }.to_json]

      expect(search(title: 'Dancing Queen', artist: 'ABBA')[:candidates].first[:tempo]).to eq(100)
    end
  end

  describe '#normalize_key' do
    subject(:service) { described_class.new(title: 'x') }

    {
      'F#' => 'F#/Gb',
      'Bb' => 'A#/Bb',
      'C' => 'C',
      'B minor' => 'Bm',
      'C#m' => 'C#m/Dbm',
      'Am' => 'Am',
      'E♭' => 'D#/Eb',
      'F# minor' => 'F#m/Gbm'
    }.each do |input, expected|
      it "normalizes #{input.inspect} to #{expected}" do
        expect(service.normalize_key(input)).to eq(expected)
      end
    end

    it 'returns nil for blank input' do
      expect(service.normalize_key('')).to be_nil
    end
  end
end
