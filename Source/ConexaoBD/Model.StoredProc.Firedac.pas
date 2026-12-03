unit Model.StoredProc.Firedac;
interface
uses
  System.SysUtils,
  Data.DB,
  FireDAC.Comp.Client,
  FireDAC.Stan.Param,
  Model.Conexao.Firedac,
  Model.Conexao.Interfaces;
Type
  TModelStoredProcFiredac = class(TInterfacedObject, iStoredProc)
    private
      FParent: iConexao;
      FDStoredProc: TFDStoredProc;
    public
      constructor Create(Parent: iConexao);
      destructor Destroy; override;
      class function New(Parent: iConexao = nil): iStoredProc;
      function StoredProcName(const AValue: String): iStoredProc;
      function Prepare: iStoredProc;
      function ParamByName(const AName: String): TFDParam;
      function ExecProc: iStoredProc;
      function StoredProc: TFDStoredProc;
  end;
implementation
{ TModelStoredProcFiredac }
constructor TModelStoredProcFiredac.Create(Parent: iConexao);
begin
  FParent:= Parent;
  FDStoredProc:= TFDStoredProc.Create(nil);
  if not Assigned(FParent) then
    FParent:= TModelConexaoFiredac.New;
  //Transaction fica nil de proposito: assim o FireDAC usa a transacao da propria conexao,
  //a mesma controlada por StartTransaction/Commit/Rollback da conexao (igual a iQuery)
  FDStoredProc.Connection:= TFDConnection(FParent.Connection);
end;
destructor TModelStoredProcFiredac.Destroy;
begin
  FreeAndNil(FDStoredProc);
  inherited;
end;
class function TModelStoredProcFiredac.New(Parent: iConexao): iStoredProc;
begin
  Result:= Self.Create(Parent);
end;
function TModelStoredProcFiredac.StoredProcName(const AValue: String): iStoredProc;
begin
  Result:= Self;
  FDStoredProc.StoredProcName:= AValue;
end;
function TModelStoredProcFiredac.Prepare: iStoredProc;
begin
  Result:= Self;
  //Carrega os parametros de entrada e saida a partir do banco
  FDStoredProc.Prepare;
end;
function TModelStoredProcFiredac.ParamByName(const AName: String): TFDParam;
begin
  Result:= FDStoredProc.ParamByName(AName);
end;
function TModelStoredProcFiredac.ExecProc: iStoredProc;
begin
  Result:= Self;
  FDStoredProc.ExecProc;
end;
function TModelStoredProcFiredac.StoredProc: TFDStoredProc;
begin
  Result:= FDStoredProc;
end;
end.
