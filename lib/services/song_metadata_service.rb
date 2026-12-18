require 'json'
require 'net/http'
require 'uri'

# Looks up song metadata from free, key-less music APIs.
#
# Deezer supplies tempo (BPM) and duration; iTunes supplies album, release
# year, genre and duration. Neither exposes a musical key, so key fields are
# always left for the user to fill in. Adding a key-aware provider (for
# example GetSongBPM, which requires an API key) means adding one more
# candidate source here and calling #normalize_key on its output.
#
# Results are advisory only: they are the best match the providers returned,
# so callers may overwrite existing metadata fields — including title and
# artist — with them. The musical key is never changed.
class SongMetadataService
  DEEZER_SEARCH_URL = 'https://api.deezer.com/search'.freeze
  DEEZER_TRACK_URL = 'https://api.deezer.com/track'.freeze
  ITUNES_SEARCH_URL = 'https://itunes.apple.com/search'.freeze

  OPEN_TIMEOUT = 2
  READ_TIMEOUT = 3
  # Total time budget for one lookup, so a slow provider cannot stall a request
  # for the sum of every individual timeout.
  TOTAL_BUDGET = 6
  USER_AGENT = 'BandHuddle/1.0'.freeze
  MAX_CANDIDATES = 3
  CACHE_TTL = 30 * 60
  CACHE_LIMIT = 200

  # Wraps Net::HTTP behind a narrow interface so tests can inject a fake
  # adapter without pulling in WebMock or VCR.
  class NetHttpAdapter
    # Returns [status_code, body]
    def get(url)
      uri = URI.parse(url)

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = OPEN_TIMEOUT
      http.read_timeout = READ_TIMEOUT

      request = Net::HTTP::Get.new(uri.request_uri)
      request['User-Agent'] = USER_AGENT
      request['Accept'] = 'application/json'

      response = http.request(request)
      [response.code.to_i, response.body]
    end
  end

  class << self
    def clear_cache!
      cache_mutex.synchronize { cache.clear }
    end

    def fetch_cached(key)
      cache_mutex.synchronize do
        entry = cache[key]
        return nil unless entry

        if entry[:expires_at] <= Time.now
          cache.delete(key)
          return nil
        end

        entry[:value]
      end
    end

    def store_cached(key, value)
      cache_mutex.synchronize do
        cache.delete(key)
        cache[key] = { value: value, expires_at: Time.now + CACHE_TTL }

        # Bound memory: drop the oldest entries once over the cap.
        cache.delete(cache.keys.first) while cache.size > CACHE_LIMIT
      end
    end

    private

    def cache
      @cache ||= {}
    end

    def cache_mutex
      @cache_mutex ||= Mutex.new
    end
  end

  def initialize(title:, artist: nil, http: nil)
    @title = title.to_s.strip
    @artist = artist.to_s.strip
    @http = http || NetHttpAdapter.new
    @deadline = Time.now + TOTAL_BUDGET
  end

  # Returns { candidates: [Hash], failures: [String] }
  #
  # candidates are sorted best-first and capped at MAX_CANDIDATES.
  # failures names providers that errored, so an empty candidate list can be
  # reported as "temporarily unavailable" rather than "not found".
  def search
    return { candidates: [], failures: [] } if @title.empty?

    cached = self.class.fetch_cached(cache_key)
    return cached if cached

    itunes_candidates, itunes_failed = itunes_candidates_with_status
    deezer_candidates, deezer_failed = deezer_candidates_with_status

    # iTunes is merged first so its album, year and genre win over Deezer's
    # compilation metadata; Deezer still fills in tempo, which iTunes lacks.
    result = {
      candidates: merge_candidates(itunes_candidates, deezer_candidates),
      failures: [('deezer' if deezer_failed), ('itunes' if itunes_failed)].compact
    }

    self.class.store_cached(cache_key, result) if result[:failures].empty?
    result
  end

  # Normalizes providers' key notation to the app's datalist values
  # (C, C#/Db, ... Am, A#m/Bbm). Unused while the key-less providers are in
  # play, but kept next to the code that will consume it.
  def normalize_key(key_string)
    key_string = key_string.to_s.gsub(/♯/, '#').gsub(/♭/, 'b').strip
    return nil if key_string.empty?

    mode = key_string.match?(/(?:minor|min|m)$/i) ? 'm' : ''
    root = key_string.sub(/\s*(?:major|maj|minor|min|m)\s*$/i, '').strip

    key_mappings = {
      'Db' => 'C#/Db',
      'C#' => 'C#/Db',
      'Eb' => 'D#/Eb',
      'D#' => 'D#/Eb',
      'Gb' => 'F#/Gb',
      'F#' => 'F#/Gb',
      'Ab' => 'G#/Ab',
      'G#' => 'G#/Ab',
      'Bb' => 'A#/Bb',
      'A#' => 'A#/Bb'
    }

    mapped = key_mappings[root] || root
    mode.empty? ? mapped : minor_key(mapped)
  end

  private

  # -- Providers ---------------------------------------------------------------

  def itunes_candidates_with_status
    [itunes_search.filter_map { |result| itunes_candidate(result) }, false]
  rescue StandardError
    [[], true]
  end

  def deezer_candidates_with_status
    [deezer_candidates, false]
  rescue StandardError
    [[], true]
  end

  # Deezer's relevance ranking likes to surface remixes and live cuts, so all
  # matches are scored first and only the best few get a detail request (each
  # one costs an extra API call).
  def deezer_candidates
    scored = deezer_search.filter_map do |track|
      next unless track.is_a?(Hash)

      score = score_for(track['title'], track.dig('artist', 'name'))
      next unless score

      [score, track]
    end

    scored.sort_by { |score, _track| -score }
          .first(MAX_CANDIDATES)
          .filter_map { |score, track| deezer_candidate(track, score) }
  end

  def itunes_search
    return [] unless within_budget?

    query = [@title, @artist].reject(&:empty?).join(' ')
    status, body = @http.get(
      "#{ITUNES_SEARCH_URL}?#{URI.encode_www_form(term: query, media: 'music', entity: 'song', limit: 10)}"
    )
    raise "iTunes responded #{status}" unless status == 200

    Array(JSON.parse(body)['results'])
  end

  def deezer_search
    return [] unless within_budget?

    query = [@title, @artist].reject(&:empty?).join(' ')
    status, body = @http.get(
      "#{DEEZER_SEARCH_URL}?#{URI.encode_www_form(q: query, limit: 25)}"
    )
    raise "Deezer responded #{status}" unless status == 200

    parsed = JSON.parse(body)
    # Deezer reports quota problems as HTTP 200 with an error payload.
    raise parsed.dig('error', 'message').to_s if parsed['error']

    Array(parsed['data'])
  end

  def itunes_candidate(result)
    return nil unless result['wrapperType'] == 'track' || result['kind'] == 'song'

    score = score_for(result['trackName'], result['artistName'])
    return nil unless score

    {
      title: result['trackName'].to_s,
      artist: result['artistName'].to_s,
      album: result['collectionName'],
      year: year_from(result['releaseDate']),
      genre: result['primaryGenreName'],
      duration: format_duration(result['trackTimeMillis'].to_i / 1000),
      tempo: nil,
      key: nil,
      sources: ['itunes'],
      score: score
    }
  rescue StandardError
    nil
  end

  def deezer_candidate(track, score)
    details = deezer_track_details(track['id'])
    tempo = details['bpm'].to_f

    {
      title: track['title'].to_s,
      artist: track.dig('artist', 'name').to_s,
      album: details.dig('album', 'title'),
      year: year_from(details['release_date']) || year_from(details.dig('album', 'release_date')),
      genre: nil,
      duration: format_duration(details['duration'] || track['duration']),
      # Deezer returns 0 when it has no tempo estimate for a track.
      tempo: tempo.positive? ? tempo.round : nil,
      key: nil,
      sources: ['deezer'],
      score: score
    }
  rescue StandardError
    nil
  end

  # Deezer's search payload has no bpm, so each candidate needs a track fetch.
  def deezer_track_details(track_id)
    return {} if track_id.nil? || !within_budget?

    status, body = @http.get("#{DEEZER_TRACK_URL}/#{track_id}")
    return {} unless status == 200

    parsed = JSON.parse(body)
    parsed.is_a?(Hash) && !parsed['error'] ? parsed : {}
  rescue StandardError
    {}
  end

  # -- Matching ----------------------------------------------------------------

  def score_for(candidate_title, candidate_artist)
    title_score = match_score(normalize(@title), normalize(candidate_title))
    return nil if title_score.zero?

    artist_points = artist_score(candidate_artist)
    return nil if artist_points.nil?

    title_score + artist_points
  end

  def match_score(wanted, candidate)
    return 0 if wanted.empty? || candidate.empty?
    return 50 if wanted == candidate
    return 25 if candidate.include?(wanted) || wanted.include?(candidate)

    0
  end

  # Exact artist matches outrank "sounds like" ones, so tribute and cover acts
  # stay visible as alternatives instead of winning the top spot.
  def artist_score(candidate_artist)
    return 0 if @artist.empty?

    wanted = normalize_artist(@artist)
    got = normalize_artist(candidate_artist)
    return nil if got.empty?
    return 30 if got == wanted

    overlap = got.split & wanted.split
    return 15 if overlap == wanted.split || overlap == got.split

    nil
  end

  def merge_candidates(*candidate_lists)
    grouped = {}

    candidate_lists.each do |candidates|
      candidates.each do |candidate|
        key = [normalize(candidate[:title]), normalize_artist(candidate[:artist])]
        grouped[key] = grouped[key] ? merge_candidate(grouped[key], candidate) : candidate
      end
    end

    grouped.values.sort_by { |candidate| -candidate[:score] }.first(MAX_CANDIDATES)
  end

  # Earlier lists win on shared fields, so pass the preferred provider first.
  def merge_candidate(existing, incoming)
    merged = existing.dup
    %i[album year genre duration tempo key].each do |field|
      merged[field] ||= incoming[field]
    end
    merged[:tempo] = preferred_tempo(existing[:tempo], incoming[:tempo])
    merged[:sources] = (existing[:sources] + incoming[:sources]).uniq
    merged[:score] = [existing[:score], incoming[:score]].max
    merged
  end

  # Releases of the same recording sometimes disagree by exactly a factor of
  # two (Deezer reports 201 for a song that is 100 BPM at half-time). When both
  # estimates are available, take the lower one.
  def preferred_tempo(existing_tempo, incoming_tempo)
    return existing_tempo || incoming_tempo if existing_tempo.nil? || incoming_tempo.nil?

    higher = [existing_tempo, incoming_tempo].max
    lower = [existing_tempo, incoming_tempo].min
    ratio = higher.to_f / lower
    (ratio - 2).abs <= 0.2 ? lower : existing_tempo
  end

  # -- Formatting --------------------------------------------------------------

  def normalize(text)
    text.to_s.downcase.gsub(/[^a-z0-9]+/, ' ').strip
  end

  # "The Killers" and "Killers" are the same artist for ranking purposes.
  def normalize_artist(text)
    normalize(text).sub(/\Athe /, '')
  end

  def within_budget?
    Time.now < @deadline
  end

  def format_duration(seconds)
    value = seconds.to_i
    return nil if value <= 0

    format('%d:%02d', value / 60, value % 60)
  end

  def year_from(value)
    match = value.to_s.match(/\A(\d{4})/)
    match ? match[1].to_i : nil
  end

  def minor_key(mapped_key)
    root, alternate = mapped_key.split('/')
    alternate ? "#{root}m/#{alternate}m" : "#{root}m"
  end

  def cache_key
    [normalize(@title), normalize(@artist)].join('|')
  end
end
