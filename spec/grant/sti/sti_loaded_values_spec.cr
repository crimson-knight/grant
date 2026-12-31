require "../../spec_helper"

class LoadedValuesSettings
  include JSON::Serializable
  property theme : String

  def initialize(@theme)
  end
end

{% begin %}
  {% adapter_literal = (env("CURRENT_ADAPTER") || "sqlite").id %}

  class LoadedValuesTeam < Grant::Base
    connection {{ adapter_literal }}
    table sti_loaded_values_teams

    column id : Int64, primary: true
    column members_count : Int32 = 0

    has_many :members, class_name: LoadedValuesMember, foreign_key: :team_id
    has_many :admins, class_name: LoadedValuesAdmin, foreign_key: :team_id
    has_many :owners, class_name: LoadedValuesOwner, foreign_key: :team_id
  end

  class LoadedValuesMember < Grant::Base
    include Grant::STI
    connection {{ adapter_literal }}
    table sti_loaded_values_members

    column id : Int64, primary: true
    column type : String
    column name : String?
    column active : Bool = true
    serialized_column :settings, LoadedValuesSettings, format: :json
    serialized_column :badge, LoadedValuesSettings, format: :json

    belongs_to :team, class_name: LoadedValuesTeam, foreign_key: team_id : Int64?, optional: true, counter_cache: :members_count
  end
{% end %}

class LoadedValuesAdmin < LoadedValuesMember
end

class LoadedValuesOwner < LoadedValuesAdmin
  detect_mutation :settings
end

# The facts of the walk. The row is an owner, stored as "Ann", not active, in a team.
LOADED_VALUES_CLASSES = %w[LoadedValuesMember LoadedValuesAdmin LoadedValuesOwner]
LOADED_VALUES_ROADS   = %w[find first all find_each association includes preload reload]
LOADED_VALUES_SAVES   = %w[save save! update]

record LoadedValuesChange, column : String, value : String | Bool | Nil,
  changes : Hash(String, Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)), row : Tuple(String?, Bool)

# What each new value changes, and the name and `active` the row holds after the save.
LOADED_VALUES_CHANGES = {
  "nil"         => LoadedValuesChange.new("name", nil, loaded_values_changes("name", "Ann", nil), {nil, false}),
  "the default" => LoadedValuesChange.new("active", true, loaded_values_changes("active", false, true), {"Ann", true}),
  "another"     => LoadedValuesChange.new("name", "Bea", loaded_values_changes("name", "Ann", "Bea"), {"Bea", false}),
  "the same"    => LoadedValuesChange.new("name", "Ann", loaded_values_changes, {"Ann", false}),
}

def loaded_values_changes
  {} of String => Tuple(Grant::Base::DirtyValue, Grant::Base::DirtyValue)
end

def loaded_values_changes(name : String, before : Grant::Base::DirtyValue, after : Grant::Base::DirtyValue)
  loaded_values_changes.merge({name => {before, after}})
end

# Loads the only row through *model*, whose association on the team is *members*.
macro loaded_values_by(road, model, members)
  case {{ road }}
  when "find"        then {{ model }}.find!({{ model }}.first!.id)
  when "first"       then {{ model }}.first!
  when "all"         then {{ model }}.all.to_a.first
  when "find_each"   then {{ model }}.find_each.first
  when "association" then LoadedValuesTeam.first!.{{ members.id }}.to_a.first
  when "includes"    then LoadedValuesTeam.includes({{ members }}).to_a.first.{{ members.id }}.to_a.first
  when "preload"     then LoadedValuesTeam.preload({{ members }}).to_a.first.{{ members.id }}.to_a.first
  when "reload"      then {{ model }}.first!.reload
  else                    raise "no road #{ {{ road }} }"
  end
end

def load_stored_owner(through : String, road : String) : LoadedValuesMember
  LoadedValuesMember.clear
  LoadedValuesTeam.clear
  team = LoadedValuesTeam.create!
  stored = LoadedValuesOwner.new(name: "Ann", active: false, team_id: team.id)
  stored.settings = LoadedValuesSettings.new("light")
  stored.badge = LoadedValuesSettings.new("gold")
  stored.save!

  owner = case through
          when "LoadedValuesMember" then loaded_values_by(road, LoadedValuesMember, :members)
          when "LoadedValuesAdmin"  then loaded_values_by(road, LoadedValuesAdmin, :admins)
          else                           loaded_values_by(road, LoadedValuesOwner, :owners)
          end
  owner.should be_a(LoadedValuesOwner)
  owner
end

def store_loaded_value(owner : LoadedValuesMember, change : LoadedValuesChange, save : String) : Bool
  return owner.update({change.column => change.value}) if save == "update"

  owner.write_attribute(change.column, change.value)
  owner.changes.should eq(change.changes)
  save == "save" ? owner.save : owner.save!
end

describe "the stored values of a subclass record" do
  before_all do
    LoadedValuesTeam.migrator.drop_and_create
    LoadedValuesMember.migrator.drop_and_create
  end

  LOADED_VALUES_CLASSES.each do |through|
    LOADED_VALUES_ROADS.each do |road|
      context "loaded through #{through} by #{road}" do
        LOADED_VALUES_CHANGES.each do |title, change|
          LOADED_VALUES_SAVES.each do |save|
            it "stores #{title} value with #{save}" do
              owner = load_stored_owner(through, road)
              owner.changed?.should be_false

              store_loaded_value(owner, change, save).should be_true

              owner.changed?.should be_false
              stored = LoadedValuesOwner.find!(owner.id)
              {stored.name, stored.active}.should eq(change.row)
            end
          end
        end

        it "names and restores the stored values" do
          owner = load_stored_owner(through, road)
          {owner.attribute_was("name"), owner.attribute_was("active")}.should eq({"Ann", false})

          owner.name = nil
          owner.active = true
          {owner.attribute_was("name"), owner.attribute_was("active")}.should eq({"Ann", false})

          owner.restore_attributes
          {owner.name, owner.active, owner.changed?}.should eq({"Ann", false, false})
        end

        it "keeps both counts right when the record moves or leaves" do
          owner = load_stored_owner(through, road)
          first_team = LoadedValuesTeam.first!
          second_team = LoadedValuesTeam.create!
          first_team.members_count.should eq(1)

          owner.team_id = second_team.id
          owner.save.should be_true
          {first_team.reload.members_count, second_team.reload.members_count}.should eq({0, 1})

          owner = load_stored_owner(through, road)
          owner.team_id = nil
          owner.save.should be_true
          LoadedValuesOwner.find!(owner.id).team_id.should be_nil
          LoadedValuesTeam.first!.members_count.should eq(0)
        end

        it "stores a serialized object that is changed in place" do
          owner = load_stored_owner(through, road)
          owner.settings.try(&.theme = "dark")

          owner.changed.should eq(["_serialized_settings"])
          owner.save.should be_true
          LoadedValuesOwner.find!(owner.id).settings.try(&.theme).should eq("dark")
        end

        # `reload` keeps no text of a serialized column, for a record of any class.
        next if road == "reload"

        it "stores the removal of a serialized object" do
          owner = load_stored_owner(through, road)
          owner.attribute_was("_serialized_badge").should eq(%({"theme":"gold"}))

          owner.badge = nil
          owner.changed.should eq(["_serialized_badge"])
          owner.save.should be_true
          LoadedValuesOwner.find!(owner.id).badge.should be_nil
        end
      end
    end
  end
end
