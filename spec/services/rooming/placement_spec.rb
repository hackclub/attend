require "rails_helper"

RSpec.describe Rooming::Placement do
  let(:event) { create(:event) }
  let(:stay) { event.main_rooming_context }
  let(:placement) { described_class.new(stay) }

  def camper(gender: "female", dob: 16.years.ago)
    participant = create(:participant, legal_first_name: "Test", legal_last_name: "Camper", date_of_birth: dob)
    create(:participant_event, event: event, participant: participant, status: "complete").tap do |pe|
      pe.create_accommodation!(gender_identity: gender)
    end
  end

  def room_of(participant_event, in_stay: stay)
    RoomAssignment.find_by(rooming_context: in_stay, participant_event: participant_event)&.room
  end

  it "leaves someone in their room when the room they're moved to is full" do
    current = stay.rooms.create!(name: "A", capacity: 2)
    full = stay.rooms.create!(name: "B", capacity: 1)
    mover = camper
    placement.place(mover, current)
    placement.place(camper, full)

    result = placement.place(mover, full)

    expect(result).not_to be_ok
    expect(result.error).to eq("B is full.")
    expect(room_of(mover)).to eq(current)
  end

  it "refuses staff-only rooms and rooms with staff in them" do
    staff_only = stay.rooms.create!(name: "Staff", capacity: 2, staff_only: true)
    with_staff = stay.rooms.create!(name: "Shared", capacity: 2, staff_names: "A. Counsellor")

    expect(placement.place(camper, staff_only).error).to eq("Staff is a staff room.")
    expect(placement.place(camper, with_staff).error).to eq("Shared has staff in it.")
    expect(RoomAssignment.where(rooming_context: stay)).to be_empty
  end

  it "refuses a room from another stay" do
    other_stay = event.rooming_contexts.create!(name: "Night after", kind: :post_event, enrollment: :everyone)
    room = other_stay.rooms.create!(capacity: 2)

    expect(placement.place(camper, room)).not_to be_ok
  end

  it "refuses someone who has withdrawn" do
    withdrawn = camper.tap { |pe| pe.update_column(:status, "withdrawn") }

    expect(placement.place(withdrawn, stay.rooms.create!(capacity: 2))).not_to be_ok
  end

  it "puts someone given a room in a list-only stay on its list" do
    night_after = event.rooming_contexts.create!(name: "Night after", kind: :post_event, enrollment: :eligible_only)
    person = camper

    result = described_class.new(night_after).place(person, night_after.rooms.create!(capacity: 2))

    expect(result).to be_ok
    expect(night_after.roster_entries.where(participant_event: person)).to exist
  end

  it "re-derives the age gap on both rooms when someone moves" do
    first = stay.rooms.create!(name: "A", capacity: 2)
    second = stay.rooms.create!(name: "B", capacity: 2)
    older = camper(dob: 18.years.ago - 1.month)
    younger = camper(dob: 14.years.ago - 1.month)
    placement.place(older, first)
    placement.place(younger, first)
    expect(RoomAssignment.where(room: first).map(&:flags)).to all(include("age_gap"))

    placement.place(younger, second)

    expect(RoomAssignment.where(room: first).map(&:flags)).to all(satisfy { |flags| !flags.key?("age_gap") })
    expect(RoomAssignment.where(room: second).map(&:flags)).to all(satisfy { |flags| !flags.key?("age_gap") })
  end
end
