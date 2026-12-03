unit Controller.Factory.StoredProc;

interface

uses
  System.SysUtils,
  Controller.Factory.Interfaces,

  Model.Conexao.Interfaces,
  Model.StoredProc.Firedac;

Type
  TControllerFactoryStoredProc = class(TInterfacedObject, iFactoryStoredProc)
    private
    public
      constructor Create;
      destructor Destroy; override;
      class function New: iFactoryStoredProc;
      function StoredProc(Connection: iConexao = nil): iStoredProc;
  end;

implementation

{ TControllerFactoryStoredProc }

constructor TControllerFactoryStoredProc.Create;
begin

end;

destructor TControllerFactoryStoredProc.Destroy;
begin

  inherited;
end;

class function TControllerFactoryStoredProc.New: iFactoryStoredProc;
begin
  Result:= Self.Create;
end;

function TControllerFactoryStoredProc.StoredProc(Connection: iConexao): iStoredProc;
begin
  Result:= TModelStoredProcFiredac.New(Connection);
end;

end.
