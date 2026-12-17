table 50111 "Vehicle Model"
{
    Caption = 'Vehicle Model';
    DataClassification = CustomerContent;

    fields
    {
        field(1; "Brand Code"; Code[20])
        {
            Caption = 'Brand Code';
            TableRelation = "Vehicle Brand"."Code";
        }
        field(2; "Code"; Code[20])
        {
            Caption = 'Code';
        }
        field(3; Name; Text[50])
        {
            Caption = 'Name';
        }
    }

    keys
    {
        key(PK; "Brand Code", "Code")
        {
            Clustered = true;
        }
    }
}
