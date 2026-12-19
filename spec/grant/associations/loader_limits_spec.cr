require "../../spec_helper"

private def enrollment_keys(values : Array(Grant::Columns::Type)) : Grant::Query::Builder(Enrollment)
  Grant::AssociationLoader.where_in(Enrollment.all, "student_id", values)
end

private def build_enrollment(student : Student) : Enrollment
  teacher = Teacher.create!(name: "teacher")
  course = Klass.create!(teacher_id: teacher.id!, name: "course")
  Enrollment.create!(student_id: student.id!, klass_id: course.id!)
end

describe Grant::AssociationLoader do
  before_all do
    Student.migrator.drop_and_create
    Teacher.migrator.drop_and_create
    Klass.migrator.drop_and_create
    Enrollment.migrator.drop_and_create
    Grant::AssociationLoader.enable(Student)
  end

  before_each do
    Enrollment.clear
    Klass.clear
    Teacher.clear
    Student.clear
  end

  describe "#where_in" do
    it "matches the owner's key and omits other owners" do
      student = Student.create!(name: "one")
      build_enrollment(student)
      build_enrollment(Student.create!(name: "two"))
      enrollment_keys([student.id!] of Grant::Columns::Type).select.map(&.student_id).should eq([student.id!])
    end

    context "at the boundary: empty and homogeneous lists" do
      it "matches nothing for no key or a nil first value" do
        build_enrollment(Student.create!(name: "one"))
        enrollment_keys([] of Grant::Columns::Type).select.should be_empty
        enrollment_keys([nil] of Grant::Columns::Type).select.should be_empty
      end

      it "narrows each supported key family" do
        enrollment_keys([Int16::MIN, Int16::MAX] of Grant::Columns::Type).to_sql.should contain(" IN ")
        enrollment_keys([Int32::MIN, Int32::MAX] of Grant::Columns::Type).to_sql.should contain(" IN ")
        enrollment_keys([Int64::MIN, Int64::MAX] of Grant::Columns::Type).to_sql.should contain(" IN ")
        enrollment_keys(["", "key"] of Grant::Columns::Type).to_sql.should contain(" IN ")
        enrollment_keys([UUID.new("00000000-0000-0000-0000-000000000000")] of Grant::Columns::Type).to_sql.should contain(" IN ")
      end
    end

    context "just past the boundary: mixed types or a single unsupported key" do
      it "refuses a second type with the offending cast" do
        expect_raises(TypeCastError, /\ACast from String to Int64 failed, at .*association_loader\.cr:\d+\z/) { enrollment_keys([1_i64, "1"] of Grant::Columns::Type) }
      end

      it "refuses Int8 and nonfinite floating keys" do
        expect_raises(ArgumentError, /\ACannot load associations by Int8 keys\z/) { enrollment_keys([1_i8] of Grant::Columns::Type) }
        [Float64::NAN, Float64::INFINITY, -Float64::INFINITY].each do |value|
          expect_raises(ArgumentError, /\ACannot load associations by Float64 keys\z/) { enrollment_keys([value] of Grant::Columns::Type) }
        end
      end
    end
  end

  describe "#set_loaded_association" do
    it "keeps an explicit nil distinct from an unloaded name" do
      student = Student.new
      student.association_loaded?(:enrollments).should be_false
      student.set_loaded_association(:enrollments, nil)
      student.association_loaded?(:enrollments).should be_true
      student.get_loaded_association(:enrollments).should be_nil
    end

    context "at the boundary: empty and singleton model arrays" do
      it "preloads zero children then extracts a single typed child" do
        student = Student.create!(name: "one")
        Grant::AssociationLoader.batch_load([student] of Grant::Base, "enrollments").should be_true
        student.get_loaded_association(:enrollments).should eq([] of Grant::Base)
        child = build_enrollment(student)
        Student.all.extract_associated(:enrollments, as: Enrollment).map(&.id!).should eq([child.id!])
      end
    end

    context "just past the boundary: one wrong member, model or association" do
      it "leaves the prior loaded value intact when the last member is invalid" do
        student = Student.new
        child = Enrollment.new
        student.set_loaded_association(:enrollments, [child])
        expect_raises(ArgumentError, /\ALoaded association arrays must contain Grant models\z/) { student.set_loaded_association(:enrollments, [child, 1]) }
        student.get_loaded_association(:enrollments).should eq([child])
      end

      it "rejects a different extraction type and an unknown name" do
        student = Student.create!(name: "one")
        build_enrollment(student)
        expect_raises(ArgumentError, /\Aextract_associated\(:enrollments\) found a Enrollment, not Student\z/) { Student.all.extract_associated(:enrollments, as: Student) }
        Grant::AssociationLoader.batch_load([student] of Grant::Base, "missing").should be_false
        expect_raises(Grant::AssociationNotFoundError, /\AAssociation named 'missing' was not found on Student; perhaps you misspelled it\?\z/) { student.association(:missing) }
      end

      it "refuses a lazy read under strict loading" do
        student = Student.create!(name: "one")
        student.strict_loading!
        expect_raises(Grant::StrictLoadingViolationError, /\AStudent#enrollments was not preloaded and strict loading is enabled\z/) { student.enrollments.count }
      end
    end
  end

  describe "#delete_all" do
    it "defaults to clearing the owner's foreign key" do
      student = Student.create!(name: "one")
      child = build_enrollment(student)
      student.enrollments.delete_all.should eq(1_i64)
      Enrollment.find!(child.id!).student_id.should be_nil
    end

    context "at the boundary: both explicit collection strategies" do
      it "distinguishes nullification from deletion even when the collection becomes empty" do
        student = Student.create!(name: "one")
        child = build_enrollment(student)
        student.enrollments.delete_all(:nullify).should eq(1_i64)
        Enrollment.find!(child.id!).student_id.should be_nil
        removed = build_enrollment(student)
        student.enrollments.delete_all(:delete_all).should eq(1_i64)
        Enrollment.where(id: removed.id!).select.should be_empty
        student.enrollments.delete_all(:delete_all).should eq(0_i64)
      end
    end

    context "just past the boundary: destroy or a snapshot without ownership" do
      it "rejects destroy without deleting the row" do
        student = Student.create!(name: "one")
        child = build_enrollment(student)
        expect_raises(ArgumentError, /\AUnknown dependent strategy :destroy for delete_all; use :nullify or :delete_all\z/) { student.enrollments.delete_all(:destroy) }
        Enrollment.find!(child.id!).student_id.should eq(student.id!)
      end

      it "requires owner and key metadata for mutation" do
        child = build_enrollment(Student.create!(name: "one"))
        snapshot = Grant::LoadedAssociationCollection(Student, Enrollment).new([child])
        snapshot.first.should eq(child)
        expect_raises(ArgumentError, /\AAssociation mutation requires owner and foreign-key context\z/) { snapshot << Enrollment.new }
        expect_raises(ArgumentError, /\AAssociation mutation requires a foreign key\z/) { snapshot.delete(child) }
        snapshot.size.should eq(1_i64)
      end
    end
  end

  describe "#assign_belongs_to" do
    it "copies one referenced key" do
      child = Enrollment.new
      student = Student.create!(name: "one")
      Grant::CompositeAssociation.assign_belongs_to(child, student, ["student_id"], ["id"])
      child.student_id.should eq(student.id!)
    end

    context "at the boundary: one value per component" do
      it "assigns two keys in order and clears them on nil" do
        child = Enrollment.new
        Grant::CompositeAssociation.assign_key(child, ["student_id", "klass_id"], [3_i64, 4_i64] of Grant::Columns::Type)
        {child.student_id, child.klass_id}.should eq({3_i64, 4_i64})
        Grant::CompositeAssociation.assign_belongs_to(child, nil, ["student_id", "klass_id"], nil)
        child.student_id.should be_nil
        child.klass_id.should be_nil
      end
    end

    context "just past the boundary: unequal key counts or absent metadata" do
      it "rejects a shorter or longer key before copying" do
        child = Enrollment.new
        expect_raises(ArgumentError, /\AA composite foreign key of 1 column\(s\) \(student_id\) cannot reference 0 key column\(s\)\z/) { Grant::CompositeAssociation.assign_belongs_to(child, Student.new, ["student_id"], [] of String) }
        expect_raises(ArgumentError, /\AA composite foreign key of 1 column\(s\) \(student_id\) cannot reference 2 key column\(s\)\z/) { Grant::CompositeAssociation.assign_belongs_to(child, Student.new, ["student_id"], ["id", "id"]) }
        expect_raises(ArgumentError, /\AEnrollment: the referenced key columns are unknown\z/) { Grant::CompositeAssociation.assign_belongs_to(child, Student.new, ["student_id"], nil) }
        child.student_id.should be_nil
      end
    end
  end
end
