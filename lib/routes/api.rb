require 'sinatra/base'
require 'json'

module Routes
end

class Routes::Api < Sinatra::Base
  configure do
    set :views, File.join(File.dirname(__FILE__), '..', '..', 'views')
  end
  
  helpers ApplicationHelpers
  
  # ============================================================================
  # API ROUTES
  # ============================================================================

  get '/api/songs' do
    require_login
    content_type :json
    
    if current_band
      songs = filter_by_current_band(Song).order(:title)
    else
      songs = []
    end
    songs.map { |song| { id: song.id, title: song.title, artist: song.artist } }.to_json
  end

  # Metadata lookup for the "Add Song" / "Add Song Catalog" forms.
  # Key-less providers only: returns title, artist, tempo, duration, album,
  # year and genre.
  get '/api/lookup_song' do
    require_login
    content_type :json

    title = params[:title].to_s.strip
    artist = params[:artist].to_s.strip

    if title.empty?
      status 400
      return { error: 'Title is required' }.to_json
    end

    result = Song.lookup_metadata(title: title, artist: artist)

    if result[:candidates].empty?
      # An upstream failure means "try again", not "this song does not exist".
      if result[:failures].any?
        status 502
        return { error: 'Metadata lookup is temporarily unavailable. Please try again.' }.to_json
      end

      status 404
      return { error: 'No matching song found. Enter the details manually.' }.to_json
    end

    { candidates: result[:candidates] }.to_json
  rescue StandardError
    status 502
    { error: 'Metadata lookup is temporarily unavailable. Please try again.' }.to_json
  end

  # ============================================================================
  # GIG MODE API ROUTES
  # ============================================================================

  # Get complete gig data for offline caching
  get '/api/gigs/:id/gig_mode' do
    require_login
    content_type :json
    headers['X-Band-Huddle-Offline-Capable'] = 'true'

    begin
      @gig = filter_by_current_band(Gig).includes(:venue, gig_songs: :song).find(params[:id])

      # Build comprehensive gig data
      gig_data = {
        id: @gig.id,
        name: @gig.name,
        notes: @gig.notes,
        performance_date: @gig.performance_date&.strftime('%Y-%m-%d'),
        start_time: @gig.start_time&.strftime('%H:%M'),
        end_time: @gig.end_time&.strftime('%H:%M'),
        venue: @gig.venue ? {
          id: @gig.venue.id,
          name: @gig.venue.name,
          location: @gig.venue.location,
          contact_name: @gig.venue.contact_name,
          phone_number: @gig.venue.phone_number
        } : nil,
        sets: {},
        total_songs: @gig.songs.count,
        estimated_duration: calculate_gig_duration(@gig.songs),
        cached_at: Time.current.iso8601
      }

      # Organize songs by sets with complete data
      gig_songs_by_set = @gig.gig_songs.includes(:song).order(:set_number, :position).group_by(&:set_number)

      gig_songs_by_set.each do |set_number, gig_songs|
        gig_data[:sets][set_number] = {
          number: set_number,
          song_count: gig_songs.count,
          estimated_duration: calculate_gig_duration(gig_songs.map(&:song)),
          songs: gig_songs.map.with_index do |gig_song, index|
            song = gig_song.song
            {
              id: song.id,
              position: index + 1,
              title: song.title,
              artist: song.artist,
              key: song.key,
              original_key: song.original_key,
              duration: song.duration,
              tempo: song.tempo,
              notes: song.notes,
              lyrics: song.lyrics,
              url: song.url,
              year: song.year,
              album: song.album,
              genre: song.genre,
              transition_data: gig_song.transition_data
            }
          end
        }
      end

      gig_data.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to fetch gig data' }.to_json
    end
  end

  # Get cache manifest for service worker
  get '/api/gigs/:id/cache_manifest' do
    require_login
    content_type :json

    begin
      @gig = filter_by_current_band(Gig).find(params[:id])

      cache_manifest = {
        gig_id: @gig.id,
        version: Time.current.to_i,
        urls_to_cache: [
          "/gigs/#{@gig.id}/gig_mode",
          "/api/gigs/#{@gig.id}/gig_mode",
          "/gig-mode.css",
          "/gig-mode.js"
        ],
        last_modified: @gig.updated_at.iso8601
      }

      cache_manifest.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to generate cache manifest' }.to_json
    end
  end

  # Check if gig data has been updated (for cache invalidation)
  get '/api/gigs/:id/last_modified' do
    require_login
    content_type :json

    begin
      @gig = filter_by_current_band(Gig).includes(gig_songs: :song).find(params[:id])

      # Find the most recent modification across gig and its songs
      last_modified = [@gig.updated_at]
      last_modified += @gig.songs.map(&:updated_at)

      {
        gig_id: @gig.id,
        last_modified: last_modified.max.iso8601,
        song_count: @gig.songs.count
      }.to_json

    rescue ActiveRecord::RecordNotFound
      status 404
      { error: 'Gig not found' }.to_json
    rescue => e
      status 500
      { error: 'Failed to check modification date' }.to_json
    end
  end

  private

  def calculate_gig_duration(songs)
    total_minutes = songs.sum do |song|
      if song.duration.present? && song.duration.match?(/^\d+:\d+$/)
        parts = song.duration.split(':').map(&:to_i)
        parts[0] + parts[1]/60.0
      else
        0
      end
    end

    if total_minutes > 0
      hours = (total_minutes / 60).to_i
      minutes = (total_minutes % 60).round

      if hours > 0
        "#{hours}h #{minutes}m"
      else
        "#{minutes}m"
      end
    else
      'N/A'
    end
  end
end
