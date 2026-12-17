table 50112 "Vehicle Variant"
{
    Caption = 'Vehicle Variant';
    DataClassification = CustomerContent;

    fields
    {
        field(1; "Brand Code"; Code[20])
        {
            Caption = 'Brand Code';
            TableRelation = "Vehicle Brand"."Code";
        }
        field(2; "Model Code"; Code[20])
        {
            Caption = 'Model Code';
        }
        field(3; "Code"; Code[20])
        {
            Caption = 'Code';
        }
        field(4; Name; Text[50])
        {
            Caption = 'Name';
        }
    }

    keys
    {
        key(PK; "Brand Code", "Model Code", "Code")
        {
            Clustered = true;
        }
    }
}
