require 'spec_helper'

RSpec.describe Gig, type: :model do
  describe 'associations' do
    it 'belongs to a band' do
      band = create(:band)
      gig = create(:gig, band: band)
      
      expect(gig.band).to eq(band)
    end

    it 'belongs to a venue optionally' do
      venue = create(:venue)
      gig = create(:gig, venue: venue)
      
      expect(gig.venue).to eq(venue)
    end

    it 'has many set list songs' do
      gig = create(:gig)
      gig_song1 = create(:gig_song, gig: gig)
      gig_song2 = create(:gig_song, gig: gig)
      
      expect(gig.gig_songs).to include(gig_song1, gig_song2)
    end

    it 'has many songs through set list songs' do
      gig = create(:gig)
      song1 = create(:song)
      song2 = create(:song)
      
      create(:gig_song, gig: gig, song: song1)
      create(:gig_song, gig: gig, song: song2)
      
      expect(gig.songs).to include(song1, song2)
    end
  end

  describe 'scopes' do
    it 'filters public events only' do
      public_gig = create(:gig, name: 'Public Gig', private_event: false)
      private_gig = create(:gig, name: 'Private Gig', private_event: true)

      expect(Gig.public_events).to include(public_gig)
      expect(Gig.public_events).not_to include(private_gig)
    end
  end

  describe 'song management' do
    it 'can add songs to the set list' do
      gig = create(:gig)
      song = create(:song)
      
      gig_song = GigSong.create!(
        gig: gig,
        song: song,
        position: 1
      )
      
      expect(gig.songs).to include(song)
      expect(gig.gig_songs).to include(gig_song)
    end

    it 'can remove songs from the set list' do
      gig = create(:gig)
      song = create(:song)
      gig_song = create(:gig_song, gig: gig, song: song)
      
      gig_song.destroy
      
      expect(gig.reload.songs).not_to include(song)
    end
  end

  describe 'destruction' do
    it 'destroys associated set list songs when destroyed' do
      gig = create(:gig)
      gig_song = create(:gig_song, gig: gig)
      
      expect { gig.destroy }.to change(GigSong, :count).by(-1)
    end
  end
end 