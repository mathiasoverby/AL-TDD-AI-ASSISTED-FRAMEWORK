table 50113 Vehicle
{
    Caption = 'Vehicle';
    DataClassification = CustomerContent;

    fields
    {
        field(1; "No."; Code[20])
        {
            Caption = 'No.';
        }
        field(2; "Brand Code"; Code[20])
        {
            Caption = 'Brand Code';
            TableRelation = "Vehicle Brand"."Code";
        }
        field(3; "Model Code"; Code[20])
        {
            Caption = 'Model Code';
            TableRelation = "Vehicle Model"."Code";
            ValidateTableRelation = false;
        }
        field(4; "Variant Code"; Code[20])
        {
            Caption = 'Variant Code';
            TableRelation = "Vehicle Variant"."Code";
            ValidateTableRelation = false;
        }
    }

    keys
    {
        key(PK; "No.")
        {
            Clustered = true;
        }
    }
}
