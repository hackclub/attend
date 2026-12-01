require "rails_helper"

RSpec.describe Rooming::AutoAssignService do
  let(:event) { create(:event) }
  let(:stay) { event.main_rooming_context }

  before { stay.create_rooming_plan!(event: event, room_capacity: 2) }

  def camper(gender: "female", dob: 16.years.ago, prefs: nil)
    participant = create(:participant, legal_first_name: "Test", legal_last_name: "Camper", date_of_birth: dob)
    create(:participant_event, event: event, participant: participant, status: "complete").tap do |pe|
      pe.create_accommodation!(gender_identity: gender, preferred_roommate_genders: prefs)
    end
  end

  def room_of(participant_event)
    RoomAssignment.find_by(rooming_context: stay, participant_event: participant_event)&.room
  end

  it "rooms people without a date of birth instead of failing the run" do
    campers = [ camper, camper(dob: nil), camper(dob: nil), camper ]

    result = described_class.new(stay).call

    expect(result).to eq(assigned: 4, unassigned: 0)
    expect(campers.map { |pe| room_of(pe) }).to all(be_present)
  end

  it "leaves other groups' rooms alone when run for one group" do
    in_group = [ camper, camper ]
    outside = camper
    kept_room = stay.rooms.create!(name: "Kept", capacity: 2)
    RoomAssignment.create!(room: kept_room, participant_event: outside)
    group = event.groups.create!(name: "Fictional cabin")
    in_group.each { |pe| GroupMembership.create!(group: group, participant_event: pe) }

    described_class.new(stay, group: group).call

    expect(room_of(outside)).to eq(kept_room)
    expect(in_group.map { |pe| room_of(pe) }).to all(be_present)
    expect(in_group.map { |pe| room_of(pe) }).not_to include(kept_room)
  end

  it "keeps a staff override and doesn't try to room that person again" do
    overridden = camper
    other = camper
    room = stay.rooms.create!(name: "Override", capacity: 2)
    RoomAssignment.create!(room: room, participant_event: overridden, staff_override: true)

    expect { described_class.new(stay).call }.not_to raise_error

    expect(room_of(overridden)).to eq(room)
    expect(room_of(other)).to be_present
    expect(RoomAssignment.where(rooming_context: stay, participant_event: overridden).count).to eq(1)
  end

  it "doesn't put a mutual pair in a room beside someone they're incompatible with" do
    stay.rooming_plan.update!(room_capacity: 4)
    sisters = [ camper(gender: "female"), camper(gender: "female") ]
    siblings = SiblingGroup.new
    sisters.each { |pe| siblings.sibling_memberships.build(participant: pe.participant) }
    siblings.save!

    boy_a = camper(gender: "male")
    boy_b = camper(gender: "male")
    RoommatePreference.create!(participant_event: boy_a, preferred_participant_event: boy_b, rank: 1)
    RoommatePreference.create!(participant_event: boy_b, preferred_participant_event: boy_a, rank: 1)

    described_class.new(stay).call

    expect(room_of(sisters.first)).to eq(room_of(sisters.last))
    expect(room_of(boy_a)).to be_present
    expect(room_of(boy_a)).to eq(room_of(boy_b))
    expect(room_of(boy_a)).not_to eq(room_of(sisters.first))
  end

  it "frees the bed of someone who has since withdrawn" do
    withdrawn = camper
    room = stay.rooms.create!(capacity: 2)
    RoomAssignment.create!(room: room, participant_event: withdrawn)
    withdrawn.update_column(:status, "withdrawn")
    camper

    described_class.new(stay).call

    expect(room_of(withdrawn)).to be_nil
  end

  it "flags the whole room when someone in it is trans or non-binary" do
    nb = camper(gender: "non_binary", prefs: [ "any" ])
    other = camper(gender: "female", prefs: [ "any" ])
    RoommatePreference.create!(participant_event: nb, preferred_participant_event: other, rank: 1)
    RoommatePreference.create!(participant_event: other, preferred_participant_event: nb, rank: 1)

    described_class.new(stay).call

    expect(room_of(nb)).to eq(room_of(other))
    flags = RoomAssignment.where(rooming_context: stay, participant_event: [ nb, other ]).map(&:flags)
    expect(flags).to all(include("trans_nb_pairing" => true))
  end
end
