tableextension 50172 "FA Ownership" extends "Fixed Asset"
{
    fields
    {
        field(50170; "Ownership Status Code"; Code[10])
        {
            Caption = 'Ownership Status Code';
            DataClassification = CustomerContent;
            TableRelation = "Ownership Status";
        }
        field(50171; "Ownership Type Code"; Code[10])
        {
            Caption = 'Ownership Type Code';
            DataClassification = CustomerContent;
            TableRelation = "Ownership Type";
        }
        field(50172; "Ownership Status Date"; Date)
        {
            Caption = 'Ownership Status Date';
            DataClassification = CustomerContent;
        }
    }
}
