require "../../spec_helper"

class CitedNote < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table cited_notes
  column id : Int64, primary: true
  belongs_to :subject, polymorphic: true, optional: true
end

private def student_query : Grant::Query::Builder(Student)
  Student.all
end

describe Grant::Query::Builder do
  describe "#joins" do
    it "resolves both hops of an unaliased through path" do
      query = student_query.joins(:klasses)
      query.to_sql.should contain("enrollments")
      query.to_sql.should contain("klasses")
    end

    context "at the boundary: one identifier and one direct target" do
      it "accepts a single underscore and trailing digits" do
        student_query.joins(:enrollments, as: "_").to_sql.should contain(" AS _")
        student_query.left_joins(:enrollments, as: "a0_").to_sql.should contain("a0_")
      end

      it "allows one raw value per placeholder and a literal with no binds" do
        student_query.joins("JOIN enrollments ON 1 = 1").to_sql.should contain("1 = 1")
        student_query.joins("JOIN enrollments ON student_id = ?", [7_i64]).to_sql.should contain("student_id = 7")
      end
    end

    context "just past the boundary: malformed aliases, missing associations and wrong binds" do
      it "rejects empty aliases, leading digits, extra parts and a final newline" do
        expect_raises(ArgumentError, /\AJoin alias must be an identifier \(got ""\)\z/) { student_query.joins(:enrollments, as: "") }
        expect_raises(ArgumentError, /\AJoin alias must be an identifier \(got "0a"\)\z/) { student_query.joins(:enrollments, as: "0a") }
        expect_raises(ArgumentError, /\AJoin alias must be an identifier \(got "a\.b"\)\z/) { student_query.joins(:enrollments, as: "a.b") }
        expect_raises(ArgumentError, /\AJoin alias must be an identifier \(got "a\\n"\)\z/) { student_query.joins(:enrollments, as: "a\n") }
      end

      it "rejects an unknown step at either level and a through alias" do
        expect_raises(ArgumentError, /\AUnknown association :missing for Student\z/) { student_query.joins(:missing) }
        expect_raises(ArgumentError, /\AUnknown association :missing for Enrollment\z/) { student_query.joins(enrollments: :missing) }
        expect_raises(ArgumentError, /\AA through association cannot be joined under an alias \(:klasses on Student\)\z/) { student_query.joins(:klasses, as: "k") }
      end

      it "rejects invalid raw bind types and counts" do
        expect_raises(ArgumentError, /\AA JOIN bind must be a column value, not Char\z/) { student_query.joins("JOIN enrollments ON id = ?", ['a']) }
        expect_raises(Grant::Sanitization::WrongNumberOfArguments, /\Awrong number of bind variables \(0 for 1\) in: JOIN enrollments ON id = \?\z/) { student_query.joins("JOIN enrollments ON id = ?", [] of Int64) }
        expect_raises(Grant::Sanitization::WrongNumberOfArguments, /\Awrong number of bind variables \(2 for 1\) in: JOIN enrollments ON id = \?\z/) { student_query.joins("JOIN enrollments ON id = ?", [1, 2]) }
      end

      it "requires a single target table for a join, subquery or eager join" do
        expect_raises(ArgumentError, /\ACannot join CitedNote#subject: a polymorphic belongs_to has no single target table\z/) { CitedNote.all.joins(:subject) }
        expect_raises(ArgumentError, /\ACannot use CitedNote#subject in a join or subquery: a polymorphic belongs_to has no single target table\z/) { CitedNote.all.where_missing([:subject]) }
        expect_raises(ArgumentError, /\ACannot eager_load polymorphic association CitedNote#subject; use includes or preload\z/) { CitedNote.eager_load(:subject).to_sql }
      end
    end
  end

  describe "#where" do
    it "resolves records only under association names" do
      Enrollment.where(student: Student.new).to_sql.should contain("IS NULL")
      Enrollment.where(student: [] of Student).to_sql.should contain("1=0")
    end

    context "at the boundary: one target or nil and identical relation structure" do
      it "allows nil for a polymorphic key and a record for a typed comparison" do
        CitedNote.where(subject: nil).to_sql.should contain("IS NULL")
        CitedNote.where(subject: Student.new).to_sql.should contain("subject_type")
      end

      it "combines two compatible predicates" do
        student_query.where(id: 1).or(student_query.where(id: 2)).to_sql.should contain(" OR ")
        student_query.where(id: 1).and(student_query.where(id: 2)).to_sql.should contain(" AND ")
      end
    end

    context "just past the boundary: missing type information or one incompatible component" do
      it "refuses a bare polymorphic id and an unknown nested table" do
        expect_raises(ArgumentError, /\ACitedNote#subject is polymorphic; pass records so the type column can be matched\z/) { CitedNote.where(subject: 1_i64) }
        expect_raises(ArgumentError, /\AUnknown table "absent" for Student; it is not an association or associated table\z/) { Student.where(absent: {id: 1}) }
      end

      it "refuses a record and a list of records on a simple column" do
        expect_raises(ArgumentError, /\A"id" is not an association of Student; a Student record cannot be compared with a column\z/) { Student.where(id: Student.new) }
        expect_raises(ArgumentError, /\A"id" is not an association of Student; records cannot be compared with a column\z/) { Student.where(id: [Student.new]) }
      end

      it "reports the different component for both combinators" do
        expect_raises(ArgumentError, /\ARelation passed to #or must be structurally compatible\. Incompatible values: \[:limit\]\z/) { student_query.or(student_query.limit(1)) }
        expect_raises(ArgumentError, /\ARelation passed to #and must be structurally compatible\. Incompatible values: \[:offset\]\z/) { student_query.and(student_query.offset(1)) }
      end
    end
  end

  describe "#in_order_of" do
    it "gives each value its requested rank" do
      student_query.in_order_of(:id, [3, 1]).to_sql.should contain("ELSE 2 END")
    end

    context "at the boundary: first and thousandth order terms" do
      it "keeps the last arm at both list lengths" do
        student_query.in_order_of(:id, [1]).to_sql.should contain("THEN 0 ELSE 1 END")
        ids = Array.new(1000) { |index| index }
        student_query.in_order_of("students.id", ids).to_sql.should contain("THEN 999 ELSE 1000 END")
      end
    end

    context "just past the boundary: empty or oversized list and non-column terms" do
      it "returns none for no values and refuses 1,001 values" do
        student_query.in_order_of(:id, [] of Int32).select.should be_empty
        expect_raises(ArgumentError, /\Ain_order_of takes at most 1000 values \(got 1001\)\z/) { student_query.in_order_of(:id, Array.new(1001, 1)) }
      end

      it "requires a column and a supported literal" do
        expect_raises(ArgumentError, /\Ain_order_of takes a column name \(got ""\)\z/) { student_query.in_order_of("", [1]) }
        expect_raises(ArgumentError, /\Ain_order_of cannot order by a BigDecimal value\z/) { student_query.in_order_of(:id, [BigDecimal.new(1)], filter: false) }
      end

      it "rejects an unrelated table and an untrusted arithmetic term" do
        expect_raises(ArgumentError, /\AUnknown query table "absent" in ORDER BY for Student\z/) { student_query.order("absent.id").to_sql }
        expect_raises(ArgumentError, /\AORDER BY "id \+ 1" is not a column or a function of columns; wrap SQL you wrote in Grant\.sql\(\.\.\.\)\z/) { student_query.order("id + 1") }
        expect_raises(ArgumentError, /\Aorder with a direction takes a column name; write the direction inside the SQL for "lower\(name\)"\z/) { student_query.order("lower(name)", :asc, nulls: :last) }
      end
    end
  end
end
